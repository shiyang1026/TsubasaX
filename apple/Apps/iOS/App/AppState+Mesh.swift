import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

private struct TunnelMeshControlTransport: MeshControlTransport {
    let sendControl: @Sendable (AppMessageRequest) async throws -> AppMessageResponse

    func sendMeshControl(method: String, path: String, body: Data?) async throws -> Data {
        let bodyJSON = body.flatMap { String(data: $0, encoding: .utf8) }
        let request = AppMessageRequest.controlRoute(
            method: method,
            path: path,
            payloadJSON: bodyJSON
        )
        let response = try await sendControl(request)
        guard let payload = response.payloadJSON else {
            return Data("{}".utf8)
        }
        return Data(payload.utf8)
    }
}

extension AppState {
    func meshExitConfig(for node: MeshNodeView) -> MeshExitConfig? {
        config.settings.mesh.exits.first {
            $0.exitNode.caseInsensitiveCompare(node.name) == .orderedSame
                || $0.exitNode == node.id
        }
    }

    func meshRelayCandidates(forExitName exitName: String) -> [MeshNodeView] {
        guard let primary = meshStatus?.primary else { return [] }
        let activeNodes = primary.activeNodes
        if let matched = activeNodes.first(where: {
            $0.name.caseInsensitiveCompare(exitName) == .orderedSame || $0.id == exitName
        }) {
            return primary.relayCandidates(for: matched)
        }
        return activeNodes.filter { node in
            node.id != primary.selfID
                && node.name.caseInsensitiveCompare(exitName) != .orderedSame
                && !node.guest
                && node.isRelayCapable
        }
    }

    func makeMeshControlClient() -> MeshControlClient {
        let client = tunnelClient
        let transport = TunnelMeshControlTransport { request in
            try await client.sendMessage(request, timeoutSeconds: 15.0)
        }
        return MeshControlClient(transport: transport)
    }

    func ensureMeshTunnelReady() async throws -> MeshControlClient {
        if !isTunnelActive, tunnelClient.currentStatus == .connected {
            handleNEStatusChange(.connected)
        }
        // iOS enforces strict Consumer mode to stay within the 50 MiB PacketTunnel Jetsam budget.
        config.settings.mesh.exposeLocalPorts = false
        let didAutoEnable = !config.settings.mesh.enabled
        let wasActive = isTunnelActive

        if didAutoEnable {
            config.settings.mesh.enabled = true
            saveConfig(requiresReconnect: wasActive)
            if wasActive {
                await reconnectToApplyChanges()
            } else {
                await connect()
            }
        } else if !isTunnelActive {
            await connect()
        }

        if vpnPermissionDenied {
            rollbackAutoEnabledMesh(didAutoEnable)
            throw TunnelManagerError.permissionDenied
        }

        if !isTunnelActive || tunnelClient.currentStatus != .connected {
            let result = await tunnelClient.waitUntilConnected(timeoutSeconds: 15.0)
            switch result {
            case .connected:
                handleNEStatusChange(.connected)
            case .failed:
                rollbackAutoEnabledMesh(didAutoEnable)
                let detail = lastErrorMessage?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                throw MeshControlClientError.transport(
                    detail.isEmpty ? "VPN 隧道未能完成启动，请检查网络或日志后重试" : detail
                )
            case .timedOut:
                rollbackAutoEnabledMesh(didAutoEnable)
                throw MeshControlClientError.transport("等待 VPN 隧道启动超时，请确认系统 VPN 状态后重试")
            }
        }

        let client = makeMeshControlClient()
        do {
            try await probeMeshControlReady(client)
            return client
        } catch {
            rollbackAutoEnabledMesh(didAutoEnable)
            throw error
        }
    }

    private func rollbackAutoEnabledMesh(_ didAutoEnable: Bool) {
        guard didAutoEnable else { return }
        config.settings.mesh.enabled = false
        saveConfig()
    }

    private func probeMeshControlReady(_ client: MeshControlClient) async throws {
        var lastError: (any Error)?
        for attempt in 0..<4 {
            do {
                _ = try await client.fetchStatus()
                return
            } catch {
                lastError = error
                if attempt < 3 {
                    try? await Task.sleep(for: .milliseconds(300))
                }
            }
        }
        if let lastError {
            throw lastError
        }
    }

    func refreshMeshStatus(silent: Bool = false) async {
        guard isTunnelActive, config.settings.mesh.enabled else {
            if !isTunnelActive {
                meshStatus = nil
            }
            return
        }
        if !silent {
            isRefreshingMesh = true
        }
        defer {
            if !silent {
                isRefreshingMesh = false
            }
        }
        do {
            meshStatus = try await makeMeshControlClient().fetchStatus()
            syncWidgetSnapshot()
        } catch {
            let reason = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "warn",
                event: "mesh_status_refresh_failed",
                message: "刷新设备组网状态失败：\(reason)"
            )
            if !silent {
                lastErrorMessage = reason
            }
        }
    }

    func createMeshNetwork(deviceName: String) async throws -> MeshCreateResponse {
        do {
            let client = try await ensureMeshTunnelReady()
            let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await client.createNetwork(
                MeshCreateRequest(name: trimmed.isEmpty ? nil : trimmed)
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                event: "mesh_created",
                message: "已创建私有设备组网",
                context: ["device": response.name]
            )
            return response
        } catch {
            recordAppLog(
                level: "error",
                event: "mesh_create_failed",
                message: "创建私有设备组网失败：\(TsubasaXLogging.redactText(error.localizedDescription))"
            )
            throw error
        }
    }

    func joinMesh(line: String, deviceName: String) async throws -> MeshJoinResponse {
        do {
            let client = try await ensureMeshTunnelReady()
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await client.join(
                MeshJoinRequest(line: trimmedLine, name: trimmedName.isEmpty ? nil : trimmedName)
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                event: "mesh_joined",
                message: "已加入设备组网",
                context: ["kind": response.kind]
            )
            return response
        } catch {
            recordAppLog(
                level: "error",
                event: "mesh_join_failed",
                message: "加入设备组网失败：\(TsubasaXLogging.redactText(error.localizedDescription))"
            )
            throw error
        }
    }

    func createMeshInvite(isServerRole: Bool, ownerKey: String) async throws -> String {
        let role = isServerRole ? "server" : "own"
        do {
            let client = try await ensureMeshTunnelReady()
            let trimmedKey = ownerKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await client.createInvite(
                MeshInviteRequest(
                    can: role,
                    ownerKey: trimmedKey.isEmpty ? nil : trimmedKey
                )
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                event: "mesh_invite_issued",
                message: "已生成设备组网邀请码",
                context: ["role": role]
            )
            return response.line
        } catch {
            recordAppLog(
                level: "error",
                event: "mesh_invite_failed",
                message: "生成设备组网邀请码失败：\(TsubasaXLogging.redactText(error.localizedDescription))"
            )
            throw error
        }
    }

    func createMeshShare(targets: [String], ownerKey: String) async throws -> String {
        do {
            let client = try await ensureMeshTunnelReady()
            let trimmedKey = ownerKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await client.createShare(
                MeshShareRequest(targets: targets, ownerKey: trimmedKey.isEmpty ? nil : trimmedKey)
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                event: "mesh_share_issued",
                message: "已生成 24 小时临时分享",
                context: ["targets_count": "\(targets.count)"]
            )
            return response.line
        } catch {
            recordAppLog(
                level: "error",
                event: "mesh_share_failed",
                message: "生成临时分享失败：\(TsubasaXLogging.redactText(error.localizedDescription))"
            )
            throw error
        }
    }

    func updateMeshNode(_ request: MeshChangeRequest) async throws {
        do {
            let client = try await ensureMeshTunnelReady()
            try await client.changeNode(request)
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                event: "mesh_node_changed",
                message: "已更新组网设备配置",
                context: ["node": request.who]
            )
            showToast("已更新设备权限与子网", style: .success)
        } catch {
            recordAppLog(
                level: "error",
                event: "mesh_node_change_failed",
                message: "更新组网设备配置失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                context: ["node": request.who]
            )
            throw error
        }
    }

    func revokeMeshMember(who: String, ownerKey: String) async throws {
        do {
            let client = try await ensureMeshTunnelReady()
            let trimmedKey = ownerKey.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await client.revoke(
                MeshRevokeRequest(who: who, ownerKey: trimmedKey.isEmpty ? nil : trimmedKey)
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                event: "mesh_revoked",
                message: "已吊销组网成员权限",
                context: ["who": who]
            )
            showToast("已吊销该设备访问权限", style: .info)
        } catch {
            recordAppLog(
                level: "error",
                event: "mesh_revoke_failed",
                message: "吊销组网成员权限失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                context: ["who": who]
            )
            throw error
        }
    }

    func leaveMesh(id: String? = nil) async {
        let scope = id ?? "primary"
        do {
            let client = try await ensureMeshTunnelReady()
            _ = try await client.leave(MeshLeaveRequest(id: id))
            if id == nil || id == "primary" {
                config.settings.mesh.exits.removeAll()
                config.disableOrphanedUserRules()
                saveConfig(requiresReconnect: true)
            }
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                event: "mesh_left",
                message: "已退出组网",
                context: ["scope": scope]
            )
            showToast(id == nil ? "已退出当前网络" : "已移除临时分享", style: .info)
        } catch {
            let reason = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "error",
                event: "mesh_leave_failed",
                message: "退出组网失败：\(reason)",
                context: ["scope": scope]
            )
            lastErrorMessage = reason
        }
    }

    func loadMeshNodeThings(nodeName: String, network: String? = nil) async {
        guard isTunnelActive else { return }
        loadingMeshThingsNode = nodeName
        defer {
            if loadingMeshThingsNode == nodeName {
                loadingMeshThingsNode = nil
            }
        }
        do {
            let response = try await makeMeshControlClient().fetchNodeThings(nodeName: nodeName, network: network)
            meshNodeThings[nodeName] = response.things
            recordAppLog(
                level: "info",
                event: "mesh_things_queried",
                message: "已获取设备服务清单",
                context: ["node": nodeName, "count": "\(response.things.count)"]
            )
        } catch {
            let reason = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "warn",
                event: "mesh_things_failed",
                message: "获取设备服务清单失败：\(reason)",
                context: ["node": nodeName]
            )
            lastErrorMessage = reason
        }
    }

    func setMeshEnableDHT(_ enabled: Bool) {
        guard config.settings.mesh.enableDHT != enabled else { return }
        config.settings.mesh.enableDHT = enabled
        config.settings.mesh.exposeLocalPorts = false
        saveConfig(requiresReconnect: true)
        recordAppLog(
            level: "info",
            event: "mesh_setting_updated",
            message: "已更新无服务器穿透设置",
            context: ["enable_dht": "\(enabled)"]
        )
    }

    func toggleMeshExit(for node: MeshNodeView) {
        if let existing = meshExitConfig(for: node) {
            removeMeshExit(id: existing.id)
            return
        }
        saveMeshExit(exitName: node.name, viaNode: "")
    }

    func saveMeshExit(exitName: String, viaNode: String, existingID: UUID? = nil) {
        let trimmedExit = exitName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedExit.isEmpty else { return }
        let rawVia = viaNode.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveVia = rawVia.caseInsensitiveCompare(trimmedExit) == .orderedSame ? "" : rawVia
        let isUpdate: Bool
        if let targetIdx = resolveExitIndex(exitName: trimmedExit, existingID: existingID) {
            config.settings.mesh.exits[targetIdx].exitNode = trimmedExit
            config.settings.mesh.exits[targetIdx].viaNode = effectiveVia
            config.settings.mesh.exits[targetIdx].enabled = true
            isUpdate = true
        } else {
            let candidate = nextUniqueMeshExitTag(for: trimmedExit)
            config.settings.mesh.exits.append(
                MeshExitConfig(tag: candidate, exitNode: trimmedExit, viaNode: effectiveVia, enabled: true)
            )
            isUpdate = false
        }
        saveConfig(requiresReconnect: true)
        recordAppLog(
            level: "info",
            event: "mesh_exit_saved",
            message: "已保存组网代理出口",
            context: [
                "exit_node": trimmedExit,
                "via_node": effectiveVia.isEmpty ? "direct" : effectiveVia,
            ]
        )
        showToast(
            isUpdate
                ? "已更新「\(trimmedExit)」出口路径，可在「策略」页切换使用"
                : "已添加「\(trimmedExit)」为代理出口，可在「策略」页切换使用",
            style: .success
        )
    }

    func removeMeshExit(id: UUID) {
        let removedExit = config.settings.mesh.exits.first(where: { $0.id == id })
        config.settings.mesh.exits.removeAll { $0.id == id }
        config.disableOrphanedUserRules()
        saveConfig(requiresReconnect: true)
        recordAppLog(
            level: "info",
            event: "mesh_exit_removed",
            message: "已移出组网代理出口",
            context: ["exit_node": removedExit?.exitNode ?? id.uuidString]
        )
        showToast("已移出出口列表", style: .info)
    }

    private func resolveExitIndex(exitName: String, existingID: UUID?) -> Int? {
        if let existingID, let idx = config.settings.mesh.exits.firstIndex(where: { $0.id == existingID }) {
            return idx
        }
        return config.settings.mesh.exits.firstIndex {
            $0.exitNode.caseInsensitiveCompare(exitName) == .orderedSame
        }
    }

    private func nextUniqueMeshExitTag(for exitName: String) -> String {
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
