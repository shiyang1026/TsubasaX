import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

extension AppState {
    func addCustomRuleSet(_ item: CustomRuleSetConfig) {
        config.customRuleSets.append(item)
        saveConfig(requiresReconnect: true)
        recordAppLog(
            level: "info",
            event: "custom_ruleset_added",
            message: "已添加自定义远程规则集",
            context: ["tag": item.tag, "format": item.format.rawValue]
        )
        if item.enabled {
            let itemID = item.id
            Task { await syncCustomRuleSet(id: itemID) }
        }
    }

    func updateCustomRuleSet(_ item: CustomRuleSetConfig) {
        guard let idx = config.customRuleSets.firstIndex(where: { $0.id == item.id }) else { return }
        let old = config.customRuleSets[idx]
        config.customRuleSets[idx] = item
        saveConfig(requiresReconnect: true)
        let shouldSync = item.enabled && (old.url != item.url || old.format != item.format || !old.enabled)
        if shouldSync {
            let itemID = item.id
            Task { await syncCustomRuleSet(id: itemID) }
        }
    }

    func toggleCustomRuleSetEnabled(id: UUID, enabled: Bool) {
        guard let idx = config.customRuleSets.firstIndex(where: { $0.id == id }),
              config.customRuleSets[idx].enabled != enabled
        else {
            return
        }
        config.customRuleSets[idx].enabled = enabled
        saveConfig(requiresReconnect: true)
    }

    func deleteCustomRuleSet(id: UUID) async {
        guard let idx = config.customRuleSets.firstIndex(where: { $0.id == id }) else { return }
        let removed = config.customRuleSets.remove(at: idx)
        saveConfig(requiresReconnect: true)

        let dirPath = paths.sharedRulesetsDirectory.path
        let tag = removed.tag
        let runtime = coreRuntime
        let store = rulesetStore

        await Task.detached(priority: .utility) {
            do {
                try runtime.deleteCustomRuleset(directory: dirPath, tag: tag)
            } catch {
                store.removeRecord(tag: tag)
            }
        }.value

        rulesets = rulesetStore.loadRecords()
        await refreshRulesetMetadataCache()
        recordAppLog(
            level: "info",
            event: "custom_ruleset_deleted",
            message: "已删除自定义远程规则集",
            context: ["tag": tag]
        )
    }

    func syncCustomRuleSet(id: UUID) async {
        guard let item = config.customRuleSets.first(where: { $0.id == id }) else { return }
        let ok = await syncCustomRuleSets([item])
        if ok {
            showToast("已同步规则集：\(item.tag)", style: .success)
        }
    }

    @discardableResult
    func syncCustomRuleSets(_ items: [CustomRuleSetConfig]) async -> Bool {
        guard !items.isEmpty else { return true }
        let existingByTag = Dictionary(uniqueKeysWithValues: rulesetStore.loadRecords().map { ($0.tag, $0) })
        let runtime = coreRuntime
        let store = rulesetStore
        var anyUpdated = false
        var allSucceeded = true

        for item in items {
            guard let url = URL(string: item.url),
                  let scheme = url.scheme?.lowercased(),
                  scheme == "https" || scheme == "http"
            else {
                store.recordFailure(tag: item.tag, url: item.url, errorMessage: "规则集地址无效")
                allSucceeded = false
                continue
            }

            do {
                let fetched = try await fetchCustomRulesetData(url: url, etag: existingByTag[item.tag]?.etag)
                if fetched.notModified {
                    store.markChecked(tag: item.tag)
                    continue
                }
                guard let rawData = fetched.data else {
                    throw BoundedDownloadError.invalidResponse
                }
                let etag = fetched.etag
                let format = item.format.rawValue
                let tag = item.tag
                let urlString = item.url

                _ = try await Task.detached(priority: .utility) {
                    let compiled: Data
                    do {
                        compiled = try runtime.validateAndCompileRuleSet(data: rawData, format: format)
                    } catch CoreBridgeError.runtimeUnavailable {
                        compiled = rawData
                    }
                    return try store.stageAndReplace(
                        tag: tag,
                        url: urlString,
                        data: compiled,
                        etag: etag
                    ) { bytes in
                        do {
                            try runtime.validateSRS(data: bytes)
                        } catch CoreBridgeError.runtimeUnavailable {
                            return
                        }
                    }
                }.value
                anyUpdated = true
            } catch {
                allSucceeded = false
                store.recordFailure(tag: item.tag, url: item.url, errorMessage: error.localizedDescription)
                recordAppLog(
                    level: "warn",
                    event: "custom_ruleset_sync_failed",
                    message: error.localizedDescription,
                    context: ["tag": item.tag]
                )
            }
        }

        rulesets = store.loadRecords()
        await refreshRulesetMetadataCache()
        if anyUpdated, isTunnelActive {
            hasPendingConfigChanges = true
        }
        return allSucceeded
    }

    private nonisolated func fetchCustomRulesetData(url: URL, etag: String?) async throws -> BoundedDownloadResult {
        do {
            return try await BoundedHTTPDownloader.fetch(
                url: url,
                etag: etag,
                timeout: 30,
                maxBytes: TsubasaXConstants.maxRulesetCacheBytes
            )
        } catch let BoundedDownloadError.httpStatus(code) {
            throw RulesetStoreError.downloadFailed(code)
        } catch let BoundedDownloadError.exceedsLimit(limit) {
            throw RulesetStoreError.exceedsBudget(limit)
        }
    }
}
