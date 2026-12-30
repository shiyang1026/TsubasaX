import Foundation
import OSLog
import TsubasaXCoreBridge
import TsubasaXShared
import UIKit

extension AppState {
    func syncSelectedDefaultMember() {
        let next = config.selectedMembers[TsubasaXConstants.groupDefault]
            ?? (config.hasActiveNodes ? TsubasaXConstants.groupAuto : TsubasaXConstants.outboundDirect)
        if selectedDefaultMember != next {
            selectedDefaultMember = next
        }
    }

    func refreshObservabilityNow() async {
        guard isTunnelActive else { return }
        switch observabilitySegment {
        case .connections:
            await refreshConnections()
        case .dns:
            await refreshDNSDecisions()
        case .logs:
            await refreshLogsIncremental()
        }
    }

    func addQuickDomainRule(host: String, outbound: String, reject: Bool) {
        var cleaned = host.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.hasPrefix("["), cleaned.hasSuffix("]"), cleaned.count >= 2 {
            cleaned = String(cleaned.dropFirst().dropLast())
        }
        if let zoneIdx = cleaned.firstIndex(of: "%") {
            cleaned = String(cleaned[..<zoneIdx])
        }
        guard !cleaned.isEmpty else { return }
        let isIP = IPv4CIDR.isIPv4Literal(cleaned) || IPv4CIDR.isIPv6Literal(cleaned)
        let kind: RuleMatcherKind = isIP ? .ipCIDR : .domain
        let normalizedDomain = cleaned.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "."))
        guard isIP || !normalizedDomain.isEmpty else { return }
        let pattern = isIP
            ? (cleaned.contains(":") ? "\(cleaned)/128" : "\(cleaned)/32")
            : normalizedDomain
        config.userRules.removeAll { $0.kind == kind && $0.pattern.caseInsensitiveCompare(pattern) == .orderedSame }
        let rule = UserRule(
            kind: kind,
            pattern: pattern,
            outbound: outbound,
            reject: reject,
            enabled: true
        )
        config.userRules.insert(rule, at: 0)
        saveConfig(requiresReconnect: true)
        let actionLabel = OutboundDisplayName.ruleActionTitle(reject: reject, outbound: outbound)
        if isTunnelActive {
            Task { [weak self] in
                guard let self else { return }
                let closed = await closeConnectionsMatching(kind: kind, pattern: pattern)
                let suffix = closed > 0 ? "（已断开 \(closed) 条存量连接）" : ""
                showToast("已添加规则：\(pattern) › \(actionLabel)\(suffix)", style: .success)
            }
        } else {
            showToast("已添加规则：\(pattern) › \(actionLabel)", style: .success)
        }
    }

    func recordAppLog(
        level: String,
        event: String,
        message: String,
        context: [String: String] = [:]
    ) {
        let entry = TsubasaXLogEntry(
            level: level,
            component: "ios-app",
            event: event,
            message: message,
            context: context
        )
        appLogStore.append(entry)
        let redacted = TsubasaXLogging.redactText(message)
        switch level {
        case "error", "fatal":
            logger.error("\(event, privacy: .public): \(redacted, privacy: .public)")
        case "warn":
            logger.warning("\(event, privacy: .public): \(redacted, privacy: .public)")
        default:
            logger.info("\(event, privacy: .public): \(redacted, privacy: .public)")
        }
    }

    func clearVisibleLogs() {
        telemetry.clearVisibleLogs()
    }

    func clearPersistedLogs() async {
        let logStore = appLogStore
        let coordinator = stateCoordinator
        await Task.detached(priority: .utility) {
            logStore.removeAll()
            coordinator.clearExtensionLogTail()
        }.value
        telemetry.clearVisibleLogs()
        showToast("已清除历史日志", style: .success)
    }

    func clearCacheAndLogs() async {
        let logStore = appLogStore
        let coordinator = stateCoordinator
        let rulesets = rulesetStore
        let diagDir = paths.privateCacheRoot.appendingPathComponent("diagnostics", isDirectory: true)
        let backupDir = paths.privateCacheRoot.appendingPathComponent("backups", isDirectory: true)
        await Task.detached(priority: .utility) {
            logStore.removeAll()
            coordinator.clearExtensionLogTail()
            rulesets.removeBackups()
            try? FileManager.default.removeItem(at: diagDir)
            try? FileManager.default.removeItem(at: backupDir)
        }.value
        exportedDiagnosticURL = nil
        telemetry.clearVisibleLogs()
        await refreshRulesetMetadataCache()
        showToast("已清理缓存与日志", style: .success)
    }

    func shouldCheckDueRefreshes(now: Date = Date()) -> Bool {
        guard now.timeIntervalSince(lastDueRefreshCheckAt) >= 600 else { return false }
        lastDueRefreshCheckAt = now
        return true
    }

    func refreshCrashHistory() {
        crashHistory = stateCoordinator.readCrashHistory()
    }

    func dismissAndResetCrashWarning() {
        stateCoordinator.resetCrashHistory()
        crashHistory = CrashHistoryRecord()
    }

    func ensureBaselineRulesetsAsync() async {
        let dirPath = paths.sharedRulesetsDirectory.path
        let runtime = coreRuntime
        let store = rulesetStore
        let updated: [RulesetRecord] = await Task.detached(priority: .utility) {
            _ = try? runtime.ensureBaselineRulesets(directory: dirPath)
            return store.loadRecords()
        }.value
        if !updated.isEmpty {
            rulesets = updated
        }
        await refreshRulesetMetadataCache()
    }

    func refreshRulesetMetadataCache() async {
        let store = rulesetStore
        let currentTags = rulesets.map(\.tag)
        let snapshot = await Task.detached(priority: .utility) {
            let total = store.totalCachedBytes()
            let backups = Set(currentTags.filter { store.hasBackup(for: $0) })
            return (total, backups)
        }.value
        rulesetCachedBytes = snapshot.0
        rulesetBackupTags = snapshot.1
    }

    func refreshDueSubscriptionsAndRulesetsIfNeeded() async {
        guard shouldCheckDueRefreshes() else { return }
        let now = Date()

        for sub in config.subscriptions where sub.enabled {
            guard let interval = sub.cadence.intervalSeconds else { continue }
            let due = sub.lastUpdatedAt.map { now.timeIntervalSince($0) >= interval } ?? true
            if due {
                try? await refreshSubscription(id: sub.id)
            }
        }

        if let rulesetInterval = config.settings.rulesetCadence.intervalSeconds {
            let current = rulesets.isEmpty ? rulesetStore.loadRecords() : rulesets
            let oldest = current.map(\.updatedAt).min() ?? Date.distantPast
            if current.isEmpty || now.timeIntervalSince(oldest) >= rulesetInterval {
                await updateAllRulesets()
            }
        }
    }

    func rollbackRuleset(tag: String) -> Bool {
        let ok = rulesetStore.rollbackToPrevious(tag: tag)
        if ok {
            rulesets = rulesetStore.loadRecords()
            rulesetBackupTags.remove(tag)
            Task { await refreshRulesetMetadataCache() }
            if isTunnelActive {
                hasPendingConfigChanges = true
            }
            showToast("已回滚规则集", style: .success)
            recordAppLog(level: "info", event: "ruleset_rolled_back", message: "回滚规则集", context: ["tag": tag])
        }
        return ok
    }

    func loadPersistedLogsIfEmpty(forceReload: Bool = false) {
        guard forceReload || telemetry.logs.isEmpty else { return }
        let dec = AtomicFileStore.makeDefaultDecoder()
        var merged: [TsubasaXLogEntry] = []

        let extTail = stateCoordinator.readExtensionLogTail()
        for line in extTail.split(separator: "\n") {
            if let entry = try? dec.decode(TsubasaXLogEntry.self, from: Data(line.utf8)) {
                merged.append(entry)
            }
        }
        for chunk in appLogStore.readRecentEntries(maxBytes: 64 * 1024) {
            for line in chunk.split(separator: "\n") {
                if let entry = try? dec.decode(TsubasaXLogEntry.self, from: Data(line.utf8)) {
                    merged.append(entry)
                }
            }
        }
        guard !merged.isEmpty else { return }
        merged.sort { $0.timestamp < $1.timestamp }
        // Offset historical persisted IDs away from live extension sequences (1..N) to keep SwiftUI IDs unique.
        let historySeqBase: UInt64 = 1 << 62
        var normalized: [TsubasaXLogEntry] = []
        let recent = merged.suffix(300)
        normalized.reserveCapacity(recent.count)
        for (idx, item) in recent.enumerated() {
            normalized.append(
                TsubasaXLogEntry(
                    seq: historySeqBase + UInt64(idx + 1),
                    timestamp: item.timestamp,
                    level: item.level,
                    component: item.component,
                    event: item.event,
                    message: item.message,
                    context: item.context
                )
            )
        }
        telemetry.replaceWithHistoricalLogs(normalized)
    }

    func updateAllRulesets() async {
        guard !isUpdatingRulesets else { return }
        isUpdatingRulesets = true
        defer { isUpdatingRulesets = false }

        let existingByTag = Dictionary(uniqueKeysWithValues: rulesetStore.loadRecords().map { ($0.tag, $0) })
        let runtime = coreRuntime
        var anyUpdated = false

        for spec in RulesetSourceSpec.defaults {
            do {
                let fetched = try await fetchRulesetData(url: spec.url, etag: existingByTag[spec.tag]?.etag)
                if fetched.notModified {
                    rulesetStore.markChecked(tag: spec.tag)
                    continue
                }
                guard let data = fetched.data else {
                    throw BoundedDownloadError.invalidResponse
                }
                let etag = fetched.etag
                let store = rulesetStore
                _ = try await Task.detached(priority: .utility) {
                    try store.stageAndReplace(
                        tag: spec.tag,
                        url: spec.url.absoluteString,
                        data: data,
                        etag: etag
                    ) { bytes in
                        try runtime.validateSRS(data: bytes)
                    }
                }.value
                anyUpdated = true
            } catch {
                rulesetStore.recordFailure(
                    tag: spec.tag,
                    url: spec.url.absoluteString,
                    errorMessage: error.localizedDescription
                )
                recordAppLog(
                    level: "warn",
                    event: "ruleset_update_failed",
                    message: error.localizedDescription,
                    context: ["tag": spec.tag]
                )
            }
        }
        rulesets = rulesetStore.loadRecords()
        await refreshRulesetMetadataCache()
        if anyUpdated, isTunnelActive {
            hasPendingConfigChanges = true
        }
        _ = await syncCustomRuleSets(config.customRuleSets.filter(\.enabled))
    }

    @discardableResult
    func exportDiagnosticBundleAsync() async -> URL? {
        guard !isExportingDiagnostic else { return exportedDiagnosticURL }
        isExportingDiagnostic = true
        diagnosticExportError = nil
        defer { isExportingDiagnostic = false }

        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let buildVer = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        let env = DiagnosticEnvironmentInfo(
            appVersion: "\(appVer) (\(buildVer))",
            osVersion: "iOS \(UIDevice.current.systemVersion)",
            coreVersion: coreRuntime.version()
        )
        let diagDir = paths.privateCacheRoot.appendingPathComponent("diagnostics", isDirectory: true)
        let configCopy = config
        let coordinator = stateCoordinator
        let logStore = appLogStore

        do {
            let url = try await Task.detached(priority: .userInitiated) {
                let fm = FileManager.default
                if let stale = try? fm.contentsOfDirectory(at: diagDir, includingPropertiesForKeys: nil) {
                    for file in stale {
                        try? fm.removeItem(at: file)
                    }
                }
                let input = DiagnosticBundleInput(
                    config: configCopy,
                    environment: env,
                    statusSnapshot: coordinator.readStatusSnapshot(),
                    crashHistory: coordinator.readCrashHistory(),
                    appLogStore: logStore,
                    extensionLogTail: coordinator.readExtensionLogTail()
                )
                return try DiagnosticBundleBuilder.buildRedactedBundle(
                    input: input,
                    outputDirectory: diagDir
                )
            }.value
            exportedDiagnosticURL = url
            diagnosticExportError = nil
            return url
        } catch {
            diagnosticExportError = "生成诊断包失败：\(error.localizedDescription)"
            return nil
        }
    }

    func clearAllLocalDataAndVPN() async {
        guard !isBusy else { return }
        isBusy = true
        defer { isBusy = false }
        cancelOfflineProbe()
        if isTunnelActive || isTransitioning {
            await disconnect(userInitiated: false)
        } else {
            outcomeTracker.clearPending()
            stopPolling()
        }
        var vpnRemoved = true
        do {
            try await tunnelClient.removePreferences()
            hasConfiguredVPNProfile = false
        } catch {
            vpnRemoved = false
            recordAppLog(level: "warn", event: "vpn_remove_failed", message: error.localizedDescription)
        }

        let kc = keychain
        let cfgStore = configStore
        let rStore = rulesetStore
        let lStore = appLogStore
        let coordinator = stateCoordinator
        let containerPaths = paths
        await Task.detached(priority: .utility) {
            kc.deleteAllSecrets()
            cfgStore.removeAll()
            rStore.removeAll()
            lStore.removeAll()
            coordinator.resetCrashHistory()
            let diagDir = containerPaths.privateCacheRoot.appendingPathComponent("diagnostics", isDirectory: true)
            let backupDir = containerPaths.privateCacheRoot.appendingPathComponent("backups", isDirectory: true)
            try? FileManager.default.removeItem(at: diagDir)
            try? FileManager.default.removeItem(at: backupDir)
            try? FileManager.default.removeItem(at: containerPaths.sharedRuntimeProfileURL)
            try? FileManager.default.removeItem(at: containerPaths.sharedRuntimeMetaURL)
            try? FileManager.default.removeItem(at: containerPaths.sharedStatusSnapshotURL)
            try? FileManager.default.removeItem(at: containerPaths.sharedExtensionLogTailURL)
        }.value

        config = AppConfig.defaultConfig(isIOS: true)
        selectedDefaultMember = TsubasaXConstants.groupAuto
        telemetry.resetAll()
        refreshingSubscriptionIDs = []
        rulesets = []
        rulesetCachedBytes = 0
        rulesetBackupTags = []
        exportedDiagnosticURL = nil
        diagnosticExportError = nil
        pendingExternalImport = nil
        connectedSince = nil
        hasPendingConfigChanges = false
        showVPNAuthorizationSheet = false
        pendingVPNAuthorizationPrompt = false
        cancelPendingRuntimePrerender()
        bumpNodeSecretsRevision()
        crashHistory = CrashHistoryRecord()
        vpnPermissionDenied = false
        lastErrorMessage = nil
        selectedTab = .home
        if vpnRemoved {
            showToast("已重置全部数据与 VPN 配置", style: .success)
        } else {
            lastErrorMessage = "本地数据已清除，请前往“设置 › 通用 › VPN 与设备管理”手动移除系统 VPN 配置"
        }
    }

    private nonisolated func fetchRulesetData(url: URL, etag: String?) async throws -> BoundedDownloadResult {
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
