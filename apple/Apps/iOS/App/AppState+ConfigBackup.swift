import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

extension AppState {
    nonisolated static let maxBackupFileBytes = 4 * 1024 * 1024

    func exportConfigBackup(mode: CoreSSOTBackupExportMode) async throws -> URL {
        let appVer = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "1.0.0"
        var secrets: [UUID: NodeSecretCredentials] = [:]
        if mode == .withCredentials {
            for node in config.nodes where node.subscriptionID == nil {
                let pass = keychain.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id)) ?? ""
                let via = keychain.getSecret(
                    account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id)
                ) ?? ""
                if !pass.isEmpty || !via.isEmpty {
                    secrets[node.id] = NodeSecretCredentials(password: pass, viaPassword: via)
                }
            }
        }

        let backupDraft = ConfigBackupMapper.buildBackup(
            from: config,
            nodeSecrets: secrets,
            platform: "ios",
            appVersion: appVer
        )
        let request = CoreSSOTBackupExportRequest(mode: mode, backup: backupDraft)
        let runtime = coreRuntime
        let backupDir = paths.privateCacheRoot.appendingPathComponent("backups", isDirectory: true)
        let suffix = mode == .withCredentials ? "credentials" : "redacted"

        let fileURL = try await Task.detached(priority: .userInitiated) {
            let exportedJSON = try CoreSSOTBridge.exportConfigBackup(request: request, runtime: runtime)
            guard let data = exportedJSON.data(using: .utf8) else {
                throw CoreBridgeError.coreFailure("配置备份 UTF-8 编码失败")
            }
            let fm = FileManager.default
            if let stale = try? fm.contentsOfDirectory(at: backupDir, includingPropertiesForKeys: nil) {
                for item in stale {
                    try? fm.removeItem(at: item)
                }
            }
            let stamp = Int(Date().timeIntervalSince1970)
            var dest = backupDir.appendingPathComponent("tsubasax-backup-\(suffix)-\(stamp).json")
            try AtomicFileStore.writeAtomic(data, to: dest, fileManager: fm)
            var resourceValues = URLResourceValues()
            resourceValues.isExcludedFromBackup = true
            try? dest.setResourceValues(resourceValues)
            if mode == .withCredentials {
                try? fm.setAttributes(
                    [.protectionKey: FileProtectionType.complete],
                    ofItemAtPath: dest.path
                )
            }
            return dest
        }.value

        recordAppLog(
            level: "info",
            event: "config_backup_exported",
            message: "已导出配置备份",
            context: ["mode": mode.rawValue]
        )
        return fileURL
    }

    func cleanupExportedBackupFile(at url: URL?) {
        guard let url else { return }
        Task.detached(priority: .utility) {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func validateConfigBackupFile(at url: URL) async throws -> CoreSSOTBackupValidationResult {
        let runtime = coreRuntime
        return try await Task.detached(priority: .userInitiated) {
            let accessed = url.startAccessingSecurityScopedResource()
            defer {
                if accessed {
                    url.stopAccessingSecurityScopedResource()
                }
            }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey])
            if let size = values?.fileSize, size > Self.maxBackupFileBytes {
                throw CoreBridgeError.invalidArguments("备份文件超过 4 MiB 上限")
            }
            let data = try Data(contentsOf: url)
            guard data.count <= Self.maxBackupFileBytes else {
                throw CoreBridgeError.invalidArguments("备份文件超过 4 MiB 上限")
            }
            guard let json = String(data: data, encoding: .utf8) else {
                throw CoreBridgeError.invalidArguments("备份文件不是有效的 UTF-8 JSON")
            }
            return try CoreSSOTBridge.validateConfigBackup(json, runtime: runtime)
        }.value
    }

    func applyValidatedConfigBackup(
        _ validation: CoreSSOTBackupValidationResult,
        mode: CoreSSOTBackupApplyMode
    ) async throws -> String {
        let hadActiveNodes = config.hasActiveNodes
        let outcome = ConfigBackupMapper.applyBackup(validation.backup, to: config, mode: mode)

        var updatedConfig = outcome.config
        if !outcome.nodeIDsNeedingPSKDerivation.isEmpty {
            let derivedByID = try await deriveImportedNodePSKsSerially(
                nodeIDs: outcome.nodeIDsNeedingPSKDerivation,
                nodes: updatedConfig.nodes,
                credentials: outcome.credentialsToStore
            )
            for idx in updatedConfig.nodes.indices {
                let nodeID = updatedConfig.nodes[idx].id
                if let derived = derivedByID[nodeID] {
                    if !derived.psk.isEmpty {
                        updatedConfig.nodes[idx].derivedPSK = derived.psk
                    }
                    if !derived.viaPSK.isEmpty {
                        updatedConfig.nodes[idx].derivedViaPSK = derived.viaPSK
                    }
                }
            }
        }

        for cred in outcome.credentialsToStore {
            if !cred.password.isEmpty {
                try keychain.setSecret(
                    cred.password,
                    account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: cred.nodeID)
                )
            }
            if !cred.viaPassword.isEmpty {
                try keychain.setSecret(
                    cred.viaPassword,
                    account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: cred.nodeID)
                )
            }
        }

        config = updatedConfig
        syncSelectedDefaultMember()
        try configStore.save(config)

        for removedID in outcome.removedNodeIDs {
            keychain.deleteSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: removedID))
            keychain.deleteSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: removedID))
        }
        if !outcome.credentialsToStore.isEmpty || !outcome.removedNodeIDs.isEmpty {
            bumpNodeSecretsRevision()
        }
        scheduleRuntimeProfilePrerender()

        if isTunnelActive {
            hasPendingConfigChanges = true
        }
        if !hadActiveNodes, config.hasActiveNodes, !hasConfiguredVPNProfile {
            pendingVPNAuthorizationPrompt = true
        }

        recordAppLog(
            level: "info",
            event: "config_backup_imported",
            message: "已应用配置备份",
            context: [
                "mode": mode.rawValue,
                "nodes": "\(validation.summary.manualNodeCount)",
                "subscriptions": "\(validation.summary.subscriptionCount)",
                "rules": "\(validation.summary.userRuleCount)",
            ]
        )
        return mode == .replace ? "已覆盖导入配置备份" : "已合并导入配置备份"
    }

    private struct SerialDerivedPSK {
        let psk: String
        let viaPSK: String
    }

    // Derive Argon2id PSKs strictly one-by-one in the host app to bound peak memory and avoid Extension KDF.
    private func deriveImportedNodePSKsSerially(
        nodeIDs: [UUID],
        nodes: [TsubasaNode],
        credentials: [BackupImportedCredential]
    ) async throws -> [UUID: SerialDerivedPSK] {
        let nodeByID = Dictionary(uniqueKeysWithValues: nodes.map { ($0.id, $0) })
        let credByID = Dictionary(uniqueKeysWithValues: credentials.map { ($0.nodeID, $0) })
        let runtime = coreRuntime

        return try await Task.detached(priority: .userInitiated) {
            var cache: [String: String] = [:]
            var results: [UUID: SerialDerivedPSK] = [:]
            for nodeID in nodeIDs {
                try Task.checkCancellation()
                guard let node = nodeByID[nodeID], let cred = credByID[nodeID] else { continue }
                var psk = node.derivedPSK
                if psk.isEmpty, !cred.password.isEmpty {
                    if let hit = cache[cred.password] {
                        psk = hit
                    } else {
                        psk = try runtime.deriveTsubasaPSK(password: cred.password)
                        cache[cred.password] = psk
                    }
                }
                var viaPSK = node.derivedViaPSK
                if viaPSK.isEmpty, !cred.viaPassword.isEmpty {
                    if let hit = cache[cred.viaPassword] {
                        viaPSK = hit
                    } else {
                        viaPSK = try runtime.deriveTsubasaPSK(password: cred.viaPassword)
                        cache[cred.viaPassword] = viaPSK
                    }
                }
                results[nodeID] = SerialDerivedPSK(psk: psk, viaPSK: viaPSK)
            }
            return results
        }.value
    }
}
