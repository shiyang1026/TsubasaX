import Foundation
import TsubasaXCoreBridge
import TsubasaXShared
#if canImport(WidgetKit)
import WidgetKit
#endif

extension AppState {
    func loadMeshRemoteOverview(nodeName: String) async {
        guard isTunnelActive else { return }
        let client = makeMeshControlClient()
        loadingMeshRemoteNode = nodeName
        defer {
            if loadingMeshRemoteNode == nodeName {
                loadingMeshRemoteNode = nil
            }
        }
        do {
            let status = try await client.fetchRemoteStatus(nodeName: nodeName)
            let proxies = try? await client.fetchRemoteProxies(nodeName: nodeName)
            let conns = try? await client.fetchRemoteConnections(nodeName: nodeName)
            let activeCount = conns?.activeConnections ?? status.activeConnections
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                status: status,
                groups: proxies?.groups ?? [],
                activeConnectionsCount: activeCount,
                updatedAt: Date(),
                remoteManageDisabled: false,
                errorMessage: nil
            )
            recordAppLog(
                level: "info",
                event: "mesh_remote_overview_loaded",
                message: "已拉取远端设备状态",
                context: ["node": nodeName, "conns": "\(activeCount)"]
            )
        } catch MeshControlClientError.remoteRouteNotFound {
            await loadRemoteServerFallback(client: client, nodeName: nodeName)
        } catch MeshControlClientError.remoteManageDisabled {
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                remoteManageDisabled: true,
                errorMessage: "对方未开启远程管理"
            )
            recordAppLog(
                level: "info",
                event: "mesh_remote_manage_denied",
                message: "对方未开启远程管理",
                context: ["node": nodeName]
            )
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                remoteManageDisabled: false,
                errorMessage: safeErr
            )
            recordAppLog(
                level: "warn",
                event: "mesh_remote_overview_failed",
                message: "拉取远端设备状态失败：\(safeErr)",
                context: ["node": nodeName]
            )
        }
    }

    func switchMeshRemoteOutbound(nodeName: String, group: String, target: String) async {
        guard isTunnelActive else { return }
        switchingMeshRemoteNode = nodeName
        defer {
            if switchingMeshRemoteNode == nodeName {
                switchingMeshRemoteNode = nil
            }
        }
        do {
            let response = try await makeMeshControlClient().switchRemoteOutbound(
                nodeName: nodeName,
                request: MeshRemoteSwitchRequest(group: group, target: target, prewarm: true, force: false)
            )
            if response.switched {
                recordAppLog(
                    level: "info",
                    event: "mesh_remote_switch_succeeded",
                    message: "远端切换出口成功",
                    context: ["node": nodeName, "group": group, "target": target]
                )
                showToast("已将「\(nodeName)」出口切换至 \(target)", style: .success)
                await loadMeshRemoteOverview(nodeName: nodeName)
            } else {
                let safeReason = TsubasaXLogging.redactText(response.reason)
                recordAppLog(
                    level: "warn",
                    event: "mesh_remote_switch_rejected",
                    message: "远端切换出口未生效：\(safeReason)",
                    context: ["node": nodeName, "group": group]
                )
                let tip = safeReason.isEmpty ? "远端切换未生效，已保持原出口" : "远端切换未生效：\(safeReason)"
                showToast(tip, style: .warning)
            }
        } catch MeshControlClientError.remoteSwitchAutoRollback {
            recordAppLog(
                level: "warn",
                event: "mesh_remote_switch_auto_rollback",
                message: "远端切换后失联，触发对端 1 分钟自动回滚",
                context: ["node": nodeName]
            )
            showToast(MeshControlClientError.remoteSwitchAutoRollback.localizedDescription, style: .warning)
        } catch MeshControlClientError.remoteManageDisabled {
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                remoteManageDisabled: true,
                errorMessage: "对方未开启远程管理"
            )
            recordAppLog(
                level: "warn",
                event: "mesh_remote_manage_denied",
                message: "远端设备拒绝切换出口：未开启远程管理",
                context: ["node": nodeName]
            )
            showToast("对方未开启远程管理", style: .warning)
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "error",
                event: "mesh_remote_switch_failed",
                message: "远端切换出口失败：\(safeErr)",
                context: ["node": nodeName]
            )
            lastErrorMessage = safeErr
        }
    }

    func setAppLanguage(_ language: AppLanguage) {
        guard config.settings.language != language else { return }
        config.settings.language = language
        saveConfig()
        recordAppLog(
            level: "info",
            event: "app_language_changed",
            message: "已切换界面语言偏好",
            context: ["language": language.rawValue]
        )
    }

    func syncTunnelStateForWidgetIntent() async {
        // Sync live NETunnelProviderManager status without triggering due subscription/ruleset network refreshes.
        if let status = try? await tunnelClient.loadExistingManager() {
            hasConfiguredVPNProfile = tunnelClient.hasInstalledManager
            handleNEStatusChange(status)
        }
    }

    // Waits for the PacketTunnel extension to reach `.connected` before a background AppIntent
    // returns so iOS does not suspend the app while widgets/Control Center still see `.connecting`.
    func connectAndWaitForWidget(timeoutSeconds: Double = 8.0) async {
        await connect()
        guard lifecycleState == .connecting || lifecycleState == .authorizing || lifecycleState == .recovering else {
            return
        }
        syncWidgetSnapshot(forceReload: true)
        _ = await tunnelClient.waitUntilConnected(timeoutSeconds: timeoutSeconds)
        clearInitialConnectGraceWindow()
        handleNEStatusChange(tunnelClient.currentStatus)
    }

    func syncWidgetSnapshot(forceReload: Bool = false) {
        let uploadRate = UInt64(max(0, telemetry.latestTrafficSample?.uploadBytesPerSec ?? 0))
        let downloadRate = UInt64(max(0, telemetry.latestTrafficSample?.downloadBytesPerSec ?? 0))
        let activeLatency = resolvedWidgetLatencyMs()
        let meshCounts = resolvedWidgetMeshCounts()
        let snapshot = WidgetStatusSnapshot(
            state: lifecycleState,
            outboundMode: config.settings.outboundMode,
            selectedNode: currentSelectedDefaultOutbound,
            isMeshOnly: config.isMeshOnlyMode,
            activeConnections: telemetry.coreStatus.activeConnections,
            uploadRateBytesPerSec: uploadRate,
            downloadRateBytesPerSec: downloadRate,
            activeLatencyMs: activeLatency,
            meshOnlineCount: meshCounts.online,
            meshTotalCount: meshCounts.total,
            updatedAt: Date()
        )
        do {
            try widgetSnapshotStore.save(snapshot)
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "warn",
                event: "widget_snapshot_save_failed",
                message: "写入共享状态快照失败：\(safeErr)"
            )
            return
        }

        let shouldReload = WidgetReloadDecision.shouldReloadTimelines(
            previous: lastSyncedWidgetSnapshot,
            current: snapshot,
            lastReloadAt: lastWidgetReloadAt,
            now: snapshot.updatedAt,
            force: forceReload
        )
        lastSyncedWidgetSnapshot = snapshot
        if shouldReload {
            lastWidgetReloadAt = snapshot.updatedAt
            #if canImport(WidgetKit)
            WidgetCenter.shared.reloadAllTimelines()
            if #available(iOS 18.0, *) {
                ControlCenter.shared.reloadAllControls()
            }
            #endif
        }
    }

    private func resolvedWidgetLatencyMs() -> Int? {
        guard isTunnelActive, !isDirectPath else { return nil }
        if let direct = telemetry.nodeDelays[currentSelectedDefaultOutbound], direct > 0 {
            return direct
        }
        if let selected = telemetry.nodeDelays[selectedDefaultMember], selected > 0 {
            return selected
        }
        if let displayed = telemetry.displayedRTTMS, displayed > 0 {
            return displayed
        }
        if let rtt = telemetry.coreStatus.primaryTsubasaTelemetry?.rttMS, rtt > 0 {
            return Int(rtt.rounded())
        }
        return nil
    }

    private func resolvedWidgetMeshCounts() -> (online: Int, total: Int) {
        guard let primary = meshStatus?.primary else { return (0, 0) }
        let activePeers = primary.nodes.filter { !$0.isRevoked }
        let online = activePeers.filter { primary.isNodeOnline($0) }.count
        return (online, activePeers.count)
    }

    private func loadRemoteServerFallback(client: MeshControlClient, nodeName: String) async {
        do {
            let obs = try await client.fetchRemoteServerObservation(nodeName: nodeName)
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                serverObservation: obs,
                updatedAt: Date(),
                remoteManageDisabled: false,
                errorMessage: nil
            )
            recordAppLog(
                level: "info",
                event: "mesh_remote_server_observed",
                message: "已拉取远端服务端观测数据",
                context: ["node": nodeName, "users": "\(obs.usersCount)", "flows": "\(obs.flowsCount)"]
            )
        } catch MeshControlClientError.remoteManageDisabled {
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                remoteManageDisabled: true,
                errorMessage: "对方未开启远程管理"
            )
            recordAppLog(
                level: "info",
                event: "mesh_remote_manage_denied",
                message: "对方未开启远程管理",
                context: ["node": nodeName]
            )
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                remoteManageDisabled: false,
                errorMessage: safeErr
            )
            recordAppLog(
                level: "warn",
                event: "mesh_remote_overview_failed",
                message: "拉取远端服务端观测失败：\(safeErr)",
                context: ["node": nodeName]
            )
        }
    }
}
