import AppKit
import Foundation
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

extension MacAppState {
    func exportDiagnosticBundle() {
        let panel = NSSavePanel()
        panel.title = "导出脱敏诊断包"
        panel.nameFieldStringValue = "tsubasax-diagnostic-\(Int(Date().timeIntervalSince1970)).txt"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        let env = DiagnosticEnvironmentInfo(
            appVersion: appVersionString,
            osVersion: ProcessInfo.processInfo.operatingSystemVersionString,
            coreVersion: helperStatus?.helperVersion ?? "unknown"
        )
        let recentMemLogs = logStore.entries.suffix(400).map { entry in
            "[\(logStore.formatTimestamp(entry.timestamp))] [\(entry.badgeText)] \(entry.message)"
        }.joined(separator: "\n")

        let input = DiagnosticBundleInput(
            config: config,
            environment: env,
            statusSnapshot: nil,
            crashHistory: CrashHistoryRecord(),
            appLogStore: rollingLogStore,
            extensionLogTail: recentMemLogs
        )
        do {
            let tempOut = try DiagnosticBundleBuilder.buildRedactedBundle(
                input: input,
                outputDirectory: paths.tempDirectory
            )
            let fm = FileManager.default
            if fm.fileExists(atPath: destination.path) {
                try fm.removeItem(at: destination)
            }
            try fm.moveItem(at: tempOut, to: destination)
            showToast("已导出脱敏诊断包", style: .success)
        } catch {
            presentError(error, context: "导出诊断包失败")
        }
    }

    func addCustomRuleSet(_ item: CustomRuleSetConfig) async {
        config.customRuleSets.append(item)
        persistConfig()
        showToast("已添加远程规则集「\(item.tag)」", style: .success)
        if item.enabled {
            await syncCustomRulesets(tags: [item.tag], includeBuiltin: false, reloadAfterSync: false)
        }
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func updateCustomRuleSet(_ item: CustomRuleSetConfig) async {
        guard let idx = config.customRuleSets.firstIndex(where: { $0.id == item.id }) else { return }
        let previous = config.customRuleSets[idx]
        config.customRuleSets[idx] = item
        persistConfig()
        let needsSync = item.enabled && (previous.url != item.url || previous.format != item.format)
        if needsSync {
            await syncCustomRulesets(tags: [item.tag], includeBuiltin: false, reloadAfterSync: false)
        }
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }

    func deleteCustomRuleSet(id: UUID) async {
        guard let removed = config.customRuleSets.first(where: { $0.id == id }) else { return }
        config.customRuleSets.removeAll { $0.id == id }
        customRulesetErrors.removeValue(forKey: removed.tag)
        rulesets.removeAll { $0.tag == removed.tag }
        persistConfig()

        if let client = controlClient, isActive {
            try? await client.deleteCustomRuleset(tag: removed.tag)
            await reloadRunningCoreIfNeeded()
        } else {
            let runtime = ssotRuntime
            let dirPath = paths.rulesetsDirectory.path
            let tag = removed.tag
            await Task.detached(priority: .utility) {
                try? runtime.deleteCustomRuleset(directory: dirPath, tag: tag)
            }.value
        }
        showToast("已删除自定义规则集「\(removed.tag)」", style: .info)
    }

    func syncCustomRulesets(
        tags: [String]? = nil,
        includeBuiltin: Bool = true,
        reloadAfterSync: Bool = true
    ) async {
        guard !isUpdatingRulesets else { return }
        isUpdatingRulesets = true
        defer { isUpdatingRulesets = false }

        let customSources = config.customRuleSets
            .filter(\.enabled)
            .map {
                CoreSSOTRulesetSyncSource(
                    tag: $0.tag,
                    url: $0.url,
                    format: $0.format.rawValue.isEmpty ? nil : $0.format.rawValue
                )
            }

        if let client = controlClient, isActive {
            let request = CoreSSOTRulesetSyncRequest(
                dir: nil,
                includeBuiltin: includeBuiltin,
                customSources: customSources.isEmpty ? nil : customSources,
                tags: tags
            )
            do {
                let response = try await client.syncRulesets(request)
                mergeSyncedRulesetRecords(response.rulesets, errors: response.errors, targetTags: tags)
                if response.errors.isEmpty {
                    showToast("规则集同步完成", style: .success)
                } else {
                    showToast("部分规则集同步失败（\(response.errors.count) 项）", style: .warning)
                }
                if reloadAfterSync {
                    await reloadRunningCoreIfNeeded()
                }
            } catch {
                presentError(error, context: "规则集同步失败")
            }
            return
        }

        let runtime = ssotRuntime
        let request = CoreSSOTRulesetSyncRequest(
            dir: paths.rulesetsDirectory.path,
            includeBuiltin: includeBuiltin,
            customSources: customSources.isEmpty ? nil : customSources,
            tags: tags
        )
        do {
            let response = try await Task.detached(priority: .userInitiated) {
                try CoreSSOTBridge.syncRulesets(request: request, runtime: runtime)
            }.value
            let converted = response.rulesets.map(CoreRulesetRecord.init(record:))
            let errors = response.errors ?? [:]
            mergeSyncedRulesetRecords(converted, errors: errors, targetTags: tags)
            if errors.isEmpty {
                showToast("规则集已同步至本地缓存", style: .success)
            } else {
                showToast("部分规则集同步失败（\(errors.count) 项）", style: .warning)
            }
        } catch {
            presentError(error, context: "离线同步规则集失败")
        }
    }

    private func mergeSyncedRulesetRecords(
        _ incoming: [CoreRulesetRecord],
        errors: [String: String],
        targetTags: [String]?
    ) {
        if let targetTags {
            for tag in targetTags {
                customRulesetErrors.removeValue(forKey: tag)
            }
            for record in incoming {
                if let idx = rulesets.firstIndex(where: { $0.tag == record.tag }) {
                    rulesets[idx] = record
                } else {
                    rulesets.append(record)
                }
            }
        } else {
            customRulesetErrors = [:]
            rulesets = incoming
        }
        for (tag, err) in errors {
            customRulesetErrors[tag] = err
        }
    }

    func exportConfigBackupJSON(mode: CoreSSOTBackupExportMode) async throws -> String {
        let backup = ConfigBackupMapper.buildBackup(
            from: config,
            nodeSecrets: collectAllManualNodeSecrets(),
            platform: "macos",
            appVersion: appVersionString
        )
        let request = CoreSSOTBackupExportRequest(mode: mode, backup: backup)
        let runtime = ssotRuntime
        return try await Task.detached(priority: .userInitiated) {
            try CoreSSOTBridge.exportConfigBackup(request: request, runtime: runtime)
        }.value
    }

    func validateConfigBackupJSON(_ rawJSON: String) async throws -> CoreSSOTBackupValidationResult {
        let runtime = ssotRuntime
        return try await Task.detached(priority: .userInitiated) {
            try CoreSSOTBridge.validateConfigBackup(rawJSON, runtime: runtime)
        }.value
    }

    func applyValidatedBackup(
        _ result: CoreSSOTBackupValidationResult,
        mode: CoreSSOTBackupApplyMode
    ) async throws {
        let outcome = ConfigBackupMapper.applyBackup(result.backup, to: config, mode: mode)
        for removedID in outcome.removedNodeIDs {
            secretStore.deleteSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: removedID))
            secretStore.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: removedID))
        }
        for cred in outcome.credentialsToStore {
            if !cred.password.isEmpty {
                try secretStore.setSecret(
                    cred.password,
                    account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: cred.nodeID)
                )
            }
            if !cred.viaPassword.isEmpty {
                try secretStore.setSecret(
                    cred.viaPassword,
                    account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: cred.nodeID)
                )
            }
        }
        if !outcome.removedNodeIDs.isEmpty || !outcome.credentialsToStore.isEmpty {
            bumpNodeSecretsRevision()
        }
        config = outcome.config
        persistConfig()
        scheduleSubscriptionAutoRefresh()
        recordAppLog(
            level: "info",
            message: "配置导入完成（模式：\(mode.rawValue)，节点：\(result.summary.manualNodeCount)，"
                + "订阅：\(result.summary.subscriptionCount)）",
            event: "config_backup_imported"
        )
        showToast(mode == .replace ? "已覆盖并导入配置" : "已合并导入配置", style: .success)
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
    }
}
