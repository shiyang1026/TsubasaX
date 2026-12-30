import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

private struct PreparedRuntimePayload {
    let fingerprint: String
    let profileJSON: String
    let profileData: Data
    let meta: SharedRuntimeMetadata
}

extension AppState {
    func bumpNodeSecretsRevision() {
        nodeSecretsRevision &+= 1
        runtimePrepareGeneration &+= 1
        lastPreparedRuntimeFingerprint = nil
    }

    func cancelPendingRuntimePrerender() {
        runtimePrerenderTask?.cancel()
        runtimePrerenderTask = nil
        runtimePrepareGeneration &+= 1
    }

    func currentRuntimeProfileFingerprint() -> String {
        RuntimeProfileFingerprint.iosFingerprint(
            config: config,
            rulesets: rulesets,
            nodeSecretsRevision: nodeSecretsRevision,
            rulesetDirectory: paths.sharedRulesetsDirectory.path,
            meshStateDirectory: paths.sharedMeshStateDirectory.path
        )
    }

    func isPreparedRuntimeCacheValid(for fingerprint: String) -> Bool {
        guard lastPreparedRuntimeFingerprint == fingerprint else { return false }
        let fm = FileManager.default
        return fm.fileExists(atPath: paths.sharedRuntimeProfileURL.path)
            && fm.fileExists(atPath: paths.sharedRuntimeMetaURL.path)
    }

    func scheduleRuntimeProfilePrerender() {
        runtimePrerenderTask?.cancel()
        guard config.canStartCore else { return }
        runtimePrerenderTask = Task(priority: .utility) { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(450))
            guard let self, !Task.isCancelled, !isTransitioning, config.canStartCore else { return }
            let fingerprint = currentRuntimeProfileFingerprint()
            guard !isPreparedRuntimeCacheValid(for: fingerprint) else { return }
            try? await prepareRuntimeFilesForTunnel(cancelPendingPrerender: false)
        }
    }

    func prepareRuntimeFilesForTunnel(cancelPendingPrerender: Bool = true) async throws {
        if cancelPendingPrerender {
            cancelPendingRuntimePrerender()
        }
        let initialFingerprint = currentRuntimeProfileFingerprint()
        if isPreparedRuntimeCacheValid(for: initialFingerprint) {
            return
        }

        // Foreground connect retries once if config/secrets mutate mid-flight during checkConfig.
        let maxAttempts = cancelPendingPrerender ? 2 : 1
        for attempt in 0..<maxAttempts {
            runtimePrepareGeneration &+= 1
            let generation = runtimePrepareGeneration

            await ensureBaselineRulesetsAsync()
            try await ensureAllActiveNodesHaveDerivedPSK()
            if !cancelPendingPrerender, Task.isCancelled || generation != runtimePrepareGeneration {
                return
            }

            let prepared = try buildPreparedRuntimePayload()
            let runtime = coreRuntime
            let jsonToCheck = prepared.profileJSON
            try await Task.detached(priority: .userInitiated) {
                try runtime.checkConfig(jsonToCheck)
            }.value

            let stillCurrent = generation == runtimePrepareGeneration
                && currentRuntimeProfileFingerprint() == prepared.fingerprint
            if !cancelPendingPrerender {
                guard !Task.isCancelled, stillCurrent else { return }
            } else if !stillCurrent {
                lastPreparedRuntimeFingerprint = nil
                if attempt + 1 < maxAttempts {
                    continue
                }
            }

            try AtomicFileStore.writeAtomic(prepared.profileData, to: paths.sharedRuntimeProfileURL)
            try AtomicFileStore.encodeAndWriteAtomic(prepared.meta, to: paths.sharedRuntimeMetaURL)
            lastPreparedRuntimeFingerprint = stillCurrent ? prepared.fingerprint : nil
            return
        }
    }

    private func buildPreparedRuntimePayload() throws -> PreparedRuntimePayload {
        let snapshotConfig = config
        let preparedFingerprint = currentRuntimeProfileFingerprint()

        var nodeSecrets: [UUID: NodeSecretCredentials] = [:]
        for node in snapshotConfig.activeNodes {
            let pass = keychain.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id)) ?? ""
            let via = keychain.getSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id)) ?? ""
            if !pass.isEmpty || !via.isEmpty {
                nodeSecrets[node.id] = NodeSecretCredentials(password: pass, viaPassword: via)
            }
        }

        paths.ensureMeshStateDirectory()

        // Use relative "cache.db" so sing-box resolves it inside the extension's private working directory
        // instead of the main app's sandbox container (which the extension cannot access).
        let renderOptions = ProfileRenderOptions(
            isIOS: true,
            cacheFilePath: "cache.db",
            rulesetDirectory: paths.sharedRulesetsDirectory.path,
            meshStateDirectory: paths.sharedMeshStateDirectory.path,
            nodeSecrets: nodeSecrets
        )
        let rendered = try CoreSSOTBridge.generateProfile(
            config: snapshotConfig,
            options: renderOptions,
            runtime: coreRuntime
        )
        guard let profileData = rendered.json.data(using: .utf8) else {
            throw ProfileGeneratorError.serializationFailed
        }

        let net = snapshotConfig.settings.mobileNetwork
        let meta = SharedRuntimeMetadata(
            outboundMode: snapshotConfig.settings.outboundMode,
            enableIPv6: snapshotConfig.settings.dns.enableIPv6,
            conservativeMTU: net.conservativeMTU,
            includeAllNetworks: net.includeAllNetworks,
            excludeLocalNetworks: net.excludeLocalNetworks,
            excludeAPNs: net.excludeAPNs,
            excludeCellularServices: net.excludeCellularServices,
            serverHosts: rendered.serverHosts,
            tunIPv4: net.tunIPv4Address,
            tunIPv6: net.tunIPv6Address,
            meshEnabled: snapshotConfig.settings.mesh.enabled
        )
        return PreparedRuntimePayload(
            fingerprint: preparedFingerprint,
            profileJSON: rendered.json,
            profileData: profileData,
            meta: meta
        )
    }
}
