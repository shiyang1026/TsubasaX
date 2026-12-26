import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

extension AppState {
    func cancelOfflineProbe() {
        offlineProbeTask?.cancel()
        offlineProbeTask = nil
    }

    func runOfflineDelayProbe(targetTags: [String]) async {
        guard !isTunnelActive, !isTransitioning else { return }
        let activeTagSet = Set(config.activeNodes.map(\.name))
        var seen = Set<String>()
        let targets = targetTags.filter { activeTagSet.contains($0) && seen.insert($0).inserted }
        guard !targets.isEmpty else { return }

        let previousTask = offlineProbeTask
        previousTask?.cancel()
        offlineProbeTask = nil
        if let previousTask {
            await previousTask.value
        }
        guard !isTunnelActive, !isTransitioning else { return }

        let task = Task { [weak self] in
            guard let self else { return }
            await executeOfflineDelayProbe(targets: targets)
        }
        offlineProbeTask = task
        await task.value
    }

    private func executeOfflineDelayProbe(targets: [String]) async {
        for tag in targets {
            telemetry.testingNodeTags.insert(tag)
        }
        defer {
            for tag in targets {
                telemetry.testingNodeTags.remove(tag)
            }
        }

        do {
            try await ensureAllActiveNodesHaveDerivedPSK()
            try Task.checkCancellation()

            let targetSet = Set(targets)
            let nodeSecrets = loadNodeSecrets(forNodeNames: targetSet)
            let configSnapshot = config

            recordAppLog(
                level: "info",
                event: "offline_probe_started",
                message: "开始宿主离线延迟测速",
                context: ["nodes": "\(targets.count)"]
            )

            try await offlineProbeRunner.probe(
                config: configSnapshot,
                nodeSecrets: nodeSecrets,
                targetTags: targets
            ) { [weak self] batchDelays in
                await MainActor.run {
                    guard let self else { return }
                    for (tag, ms) in batchDelays {
                        self.telemetry.nodeDelays[tag] = ms
                        self.telemetry.testingNodeTags.remove(tag)
                    }
                }
            }

            recordAppLog(
                level: "info",
                event: "offline_probe_completed",
                message: "宿主离线延迟测速完成",
                context: ["nodes": "\(targets.count)"]
            )
        } catch is CancellationError {
            recordAppLog(level: "info", event: "offline_probe_cancelled", message: "已取消宿主离线延迟测速")
        } catch {
            lastErrorMessage = "离线测速失败：\(error.localizedDescription)"
            recordAppLog(level: "warn", event: "offline_probe_failed", message: error.localizedDescription)
        }
    }

    private func loadNodeSecrets(forNodeNames names: Set<String>) -> [UUID: NodeSecretCredentials] {
        var secrets: [UUID: NodeSecretCredentials] = [:]
        for node in config.activeNodes where names.contains(node.name) {
            let pass = keychain.getSecret(account: TsubasaXKeychainStore.nodePasswordAccount(nodeID: node.id)) ?? ""
            let via = keychain.getSecret(account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: node.id)) ?? ""
            if !pass.isEmpty || !via.isEmpty {
                secrets[node.id] = NodeSecretCredentials(password: pass, viaPassword: via)
            }
        }
        return secrets
    }
}
