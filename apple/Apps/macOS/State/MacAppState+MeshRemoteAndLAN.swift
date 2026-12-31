import Foundation
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXShared

extension MacAppState {
    func setMeshAllowRemoteManage(_ enabled: Bool) async {
        guard config.settings.mesh.allowRemoteManage != enabled else { return }
        config.settings.mesh.allowRemoteManage = enabled
        persistConfig()
        recordAppLog(
            level: "info",
            message: "已更新允许远端管理设置（allow_remote_manage=\(enabled)）",
            event: "mesh_setting_updated"
        )
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
        showToast(enabled ? "已允许网内管理设备远程控制本机" : "已关闭远程控制本机", style: .info)
    }

    func loadMeshRemoteOverview(nodeName: String) async {
        guard let client = controlClient else { return }
        let meshClient = client.makeMeshClient()
        loadingMeshRemoteNode = nodeName
        defer {
            if loadingMeshRemoteNode == nodeName {
                loadingMeshRemoteNode = nil
            }
        }
        do {
            let status = try await meshClient.fetchRemoteStatus(nodeName: nodeName)
            let proxies = try? await meshClient.fetchRemoteProxies(nodeName: nodeName)
            let conns = try? await meshClient.fetchRemoteConnections(nodeName: nodeName)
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
                message: "已拉取远端设备状态（node=\(nodeName)，conns=\(activeCount)）",
                event: "mesh_remote_overview_loaded"
            )
        } catch MeshControlClientError.remoteRouteNotFound {
            await loadRemoteServerFallback(meshClient: meshClient, nodeName: nodeName)
        } catch MeshControlClientError.remoteManageDisabled {
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                remoteManageDisabled: true,
                errorMessage: "对方未开启远程管理"
            )
            recordAppLog(
                level: "info",
                message: "远端设备未开启远程管理（node=\(nodeName)）",
                event: "mesh_remote_manage_denied"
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
                message: "拉取远端设备状态失败（node=\(nodeName)）：\(safeErr)",
                event: "mesh_remote_overview_failed"
            )
        }
    }

    func switchMeshRemoteOutbound(nodeName: String, group: String, target: String) async {
        guard let client = controlClient else { return }
        switchingMeshRemoteNode = nodeName
        defer {
            if switchingMeshRemoteNode == nodeName {
                switchingMeshRemoteNode = nil
            }
        }
        do {
            let response = try await client.makeMeshClient().switchRemoteOutbound(
                nodeName: nodeName,
                request: MeshRemoteSwitchRequest(group: group, target: target, prewarm: true, force: false)
            )
            if response.switched {
                recordAppLog(
                    level: "info",
                    message: "远端切换出口成功（node=\(nodeName)，group=\(group)，target=\(target)）",
                    event: "mesh_remote_switch_succeeded"
                )
                showToast("已将「\(nodeName)」出口切换至 \(target)", style: .success)
                await loadMeshRemoteOverview(nodeName: nodeName)
            } else {
                let safeReason = TsubasaXLogging.redactText(response.reason)
                recordAppLog(
                    level: "warn",
                    message: "远端切换出口未生效（node=\(nodeName)，reason=\(safeReason)）",
                    event: "mesh_remote_switch_rejected"
                )
                let tip = safeReason.isEmpty ? "远端切换未生效，已保持原出口" : "远端切换未生效：\(safeReason)"
                showToast(tip, style: .warning)
            }
        } catch MeshControlClientError.remoteSwitchAutoRollback {
            recordAppLog(
                level: "warn",
                message: "远端切换后失联，触发对端 1 分钟自动回滚（node=\(nodeName)）",
                event: "mesh_remote_switch_auto_rollback"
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
                message: "远端设备拒绝切换出口：未开启远程管理（node=\(nodeName)）",
                event: "mesh_remote_manage_denied"
            )
            showToast("对方未开启远程管理", style: .warning)
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "error",
                message: "远端切换出口失败（node=\(nodeName)）：\(safeErr)",
                event: "mesh_remote_switch_failed"
            )
            showToast("远端切换失败：\(safeErr)", style: .error)
        }
    }

    @discardableResult
    func addLANDeviceKey(name rawName: String) async throws -> LANDeviceKey {
        let normalized = try LANDeviceKeyGenerator.normalizeDeviceName(rawName)
        if config.settings.desktopNetwork.lanDevices.contains(where: {
            $0.name.caseInsensitiveCompare(normalized) == .orderedSame
        }) {
            throw LANDeviceKeyError.duplicateDeviceName
        }
        let secretKey = try LANDeviceKeyGenerator.generateKey()
        let device = LANDeviceKey(name: normalized, key: secretKey, enabled: true)
        config.settings.desktopNetwork.lanDevices.append(device)
        persistConfig()
        recordAppLog(
            level: "info",
            message: "已创建受控局域网设备密钥（device=\(normalized)，id=\(device.id.uuidString)）",
            event: "lan_device_key_created"
        )
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
        showToast("已为「\(normalized)」生成局域网设备密钥", style: .success)
        return device
    }

    func revokeLANDeviceKey(id: UUID) async {
        guard let removed = config.settings.desktopNetwork.lanDevices.first(where: { $0.id == id }) else { return }
        config.settings.desktopNetwork.lanDevices.removeAll { $0.id == id }
        persistConfig()
        recordAppLog(
            level: "info",
            message: "已吊销受控局域网设备密钥（device=\(removed.name)，id=\(removed.id.uuidString)）",
            event: "lan_device_key_revoked"
        )
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
        showToast("已吊销「\(removed.name)」的局域网密钥", style: .info)
    }

    func setAppLanguage(_ language: AppLanguage) {
        guard config.settings.language != language else { return }
        config.settings.language = language
        persistConfig()
        recordAppLog(
            level: "info",
            message: "已切换界面语言偏好（language=\(language.rawValue)）",
            event: "app_language_changed"
        )
    }

    private func loadRemoteServerFallback(meshClient: MeshControlClient, nodeName: String) async {
        do {
            let obs = try await meshClient.fetchRemoteServerObservation(nodeName: nodeName)
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                serverObservation: obs,
                updatedAt: Date(),
                remoteManageDisabled: false,
                errorMessage: nil
            )
            recordAppLog(
                level: "info",
                message: "已拉取远端服务端观测数据（node=\(nodeName)，users=\(obs.usersCount)，flows=\(obs.flowsCount)）",
                event: "mesh_remote_server_observed"
            )
        } catch MeshControlClientError.remoteManageDisabled {
            meshRemoteSnapshots[nodeName] = MeshRemoteNodeSnapshot(
                nodeName: nodeName,
                remoteManageDisabled: true,
                errorMessage: "对方未开启远程管理"
            )
            recordAppLog(
                level: "info",
                message: "远端服务端未开启远程管理（node=\(nodeName)）",
                event: "mesh_remote_manage_denied"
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
                message: "拉取远端服务端观测失败（node=\(nodeName)）：\(safeErr)",
                event: "mesh_remote_overview_failed"
            )
        }
    }

    func resolveExitIndex(exitName: String, existingID: UUID?) -> Int? {
        if let existingID, let idx = config.settings.mesh.exits.firstIndex(where: { $0.id == existingID }) {
            return idx
        }
        return config.settings.mesh.exits.firstIndex {
            $0.exitNode.caseInsensitiveCompare(exitName) == .orderedSame
        }
    }

    func nextUniqueMeshExitTag(for exitName: String) -> String {
        let baseTag = "组网 · \(exitName)"
        let used = config.effectiveOutboundTags()
        var candidate = baseTag
        var suffix = 2
        while used.contains(candidate) {
            candidate = "\(baseTag) (\(suffix))"
            suffix += 1
        }
        return candidate
    }
}
