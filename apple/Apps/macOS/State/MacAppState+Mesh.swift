import Foundation
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

@MainActor
private enum MeshThingsLoadTracker {
    static var activeToken: UUID?
    static var inFlightNodes: Set<String> = []
}

extension MacAppState {
    var selectedMeshNode: MeshNodeView? {
        guard let primary = meshStatus?.primary else { return nil }
        let activeNodes = primary.activeNodes
        if let id = selectedMeshNodeID, let match = activeNodes.first(where: { $0.id == id }) {
            return match
        }
        if let selfNode = primary.selfNode, !selfNode.isRevoked {
            return selfNode
        }
        return activeNodes.first
    }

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

    func ensureMeshControlClient() async throws -> MeshControlClient {
        let transitionDeadline = Date().addingTimeInterval(8.0)
        while isTransitioning, Date() < transitionDeadline {
            try? await Task.sleep(for: .milliseconds(100))
        }

        let didAutoEnable = !config.settings.mesh.enabled
        if didAutoEnable {
            config.settings.mesh.enabled = true
            persistConfig()
            let err: (any Error)? = if isActive {
                await reloadRunningCoreIfNeeded()
            } else {
                await startProxy()
            }
            if let err {
                rollbackAutoEnabledMesh(didAutoEnable)
                throw err
            }
        } else if !isActive {
            if let err = await startProxy() {
                throw err
            }
        }

        guard let client = controlClient else {
            rollbackAutoEnabledMesh(didAutoEnable)
            throw MeshControlClientError.transport("核心服务未运行，无法连接设备组网接口")
        }

        let meshClient = client.makeMeshClient()
        do {
            try await probeMeshControlReady(meshClient)
            return meshClient
        } catch {
            rollbackAutoEnabledMesh(didAutoEnable)
            throw error
        }
    }

    private func rollbackAutoEnabledMesh(_ didAutoEnable: Bool) {
        guard didAutoEnable else { return }
        config.settings.mesh.enabled = false
        persistConfig()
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
                    try? await Task.sleep(for: .milliseconds(250))
                }
            }
        }
        if let lastError {
            throw lastError
        }
    }

    func refreshMeshStatus(silent: Bool = false) async {
        guard let client = controlClient else {
            meshStatus = nil
            clearMeshThingsLoadingState()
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
            let status = try await client.makeMeshClient().fetchStatus()
            meshStatus = status
            if let primary = status.primary {
                let activeNodes = primary.activeNodes
                if selectedMeshNodeID == nil || !activeNodes.contains(where: { $0.id == selectedMeshNodeID }) {
                    let activeSelfID = primary.selfNode?.isRevoked == false ? primary.selfID : ""
                    selectedMeshNodeID = activeSelfID.isEmpty ? activeNodes.first?.id : activeSelfID
                }
                if config.settings.mesh.exposeLocalPorts,
                   let selfNode = primary.selfNode,
                   !selfNode.isRevoked,
                   !selfNode.name.isEmpty,
                   meshNodeThings[selfNode.name] == nil,
                   !MeshThingsLoadTracker.inFlightNodes.contains(selfNode.name)
                {
                    await loadMeshNodeThings(nodeName: selfNode.name, silent: true)
                }
            } else {
                selectedMeshNodeID = nil
                clearMeshThingsLoadingState()
            }
        } catch {
            recordAppLog(
                level: "warn",
                message: "刷新设备组网状态失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_status_refresh_failed"
            )
            if !silent {
                presentError(error, context: "刷新设备状态失败")
            }
        }
    }

    func createMeshNetwork(deviceName: String) async throws -> MeshCreateResponse {
        do {
            let client = try await ensureMeshControlClient()
            let trimmed = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await client.createNetwork(
                MeshCreateRequest(name: trimmed.isEmpty ? nil : trimmed)
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                message: "已创建新的设备组网（设备：\(response.name)）",
                event: "mesh_created"
            )
            return response
        } catch {
            recordAppLog(
                level: "error",
                message: "创建设备组网失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_create_failed"
            )
            throw error
        }
    }

    func joinMesh(line: String, deviceName: String) async throws -> MeshJoinResponse {
        do {
            let client = try await ensureMeshControlClient()
            let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedName = deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await client.join(
                MeshJoinRequest(line: trimmedLine, name: trimmedName.isEmpty ? nil : trimmedName)
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                message: "已加入设备组网（类型：\(response.kind)）",
                event: "mesh_joined"
            )
            return response
        } catch {
            recordAppLog(
                level: "error",
                message: "加入设备组网失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_join_failed"
            )
            throw error
        }
    }

    func createMeshInvite(isServerRole: Bool, ownerKey: String) async throws -> String {
        let role = isServerRole ? "server" : "own"
        do {
            let client = try await ensureMeshControlClient()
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
                message: "已生成设备组网邀请码（角色：\(role)）",
                event: "mesh_invite_issued"
            )
            return response.line
        } catch {
            recordAppLog(
                level: "error",
                message: "生成设备组网邀请码失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_invite_failed"
            )
            throw error
        }
    }

    func createMeshShare(targets: [String], ownerKey: String) async throws -> String {
        do {
            let client = try await ensureMeshControlClient()
            let trimmedKey = ownerKey.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await client.createShare(
                MeshShareRequest(targets: targets, ownerKey: trimmedKey.isEmpty ? nil : trimmedKey)
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                message: "已生成 24 小时临时分享（目标数：\(targets.count)）",
                event: "mesh_share_issued"
            )
            return response.line
        } catch {
            recordAppLog(
                level: "error",
                message: "生成临时分享失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_share_failed"
            )
            throw error
        }
    }

    func updateMeshNode(_ request: MeshChangeRequest) async throws {
        do {
            let client = try await ensureMeshControlClient()
            try await client.changeNode(request)
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                message: "已更新组网设备配置（目标：\(request.who)）",
                event: "mesh_node_changed"
            )
            showToast("已更新设备权限与子网", style: .success)
        } catch {
            recordAppLog(
                level: "error",
                message: "更新组网设备配置失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_node_change_failed"
            )
            throw error
        }
    }

    func revokeMeshMember(who: String, ownerKey: String) async throws {
        do {
            let client = try await ensureMeshControlClient()
            let trimmedKey = ownerKey.trimmingCharacters(in: .whitespacesAndNewlines)
            _ = try await client.revoke(
                MeshRevokeRequest(who: who, ownerKey: trimmedKey.isEmpty ? nil : trimmedKey)
            )
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                message: "已吊销组网成员权限（目标：\(who)）",
                event: "mesh_revoked"
            )
            showToast("已吊销该设备访问权限", style: .info)
        } catch {
            recordAppLog(
                level: "error",
                message: "吊销组网成员权限失败：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_revoke_failed"
            )
            throw error
        }
    }

    func leaveMesh(id: String? = nil) async {
        let scope = id ?? "primary"
        do {
            let client = try await ensureMeshControlClient()
            _ = try await client.leave(MeshLeaveRequest(id: id))
            if id == nil || id == "primary" {
                config.settings.mesh.exits.removeAll()
                config.disableOrphanedUserRules()
                meshNodeThings.removeAll()
                clearMeshThingsLoadingState(clearInFlight: true)
                meshRemoteSnapshots.removeAll()
                loadingMeshRemoteNode = nil
                persistConfig()
                if isActive {
                    await reloadRunningCoreIfNeeded()
                }
            }
            await refreshMeshStatus(silent: true)
            recordAppLog(
                level: "info",
                message: "已退出组网（范围：\(scope)）",
                event: "mesh_left"
            )
            showToast(id == nil ? "已退出当前网络" : "已移除临时分享", style: .info)
        } catch {
            recordAppLog(
                level: "error",
                message: "退出组网失败（范围：\(scope)）：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_leave_failed"
            )
            presentError(error, context: "退出网络失败")
        }
    }

    func loadMeshNodeThings(nodeName: String, network: String? = nil, silent: Bool = false) async {
        guard !nodeName.isEmpty else { return }
        guard let client = controlClient else {
            clearMeshThingsLoadingState()
            return
        }
        guard !MeshThingsLoadTracker.inFlightNodes.contains(nodeName) else { return }

        let token = UUID()
        MeshThingsLoadTracker.inFlightNodes.insert(nodeName)
        MeshThingsLoadTracker.activeToken = token
        loadingMeshThingsNode = nodeName
        defer {
            MeshThingsLoadTracker.inFlightNodes.remove(nodeName)
            if MeshThingsLoadTracker.activeToken == token {
                MeshThingsLoadTracker.activeToken = nil
                if loadingMeshThingsNode == nodeName { loadingMeshThingsNode = nil }
            }
        }
        do {
            let response = try await client.makeMeshClient().fetchNodeThings(nodeName: nodeName, network: network)
            meshNodeThings[nodeName] = response.things
            recordAppLog(
                level: "info",
                message: "已获取设备服务清单（设备：\(nodeName)，端口数：\(response.things.count)）",
                event: "mesh_things_queried"
            )
        } catch {
            if Task.isCancelled || error is CancellationError { return }
            recordAppLog(
                level: "warn",
                message: "获取设备服务清单失败（设备：\(nodeName)）：\(TsubasaXLogging.redactText(error.localizedDescription))",
                event: "mesh_things_failed"
            )
            if !silent { presentError(error, context: "获取设备服务清单失败") }
        }
    }

    private func clearMeshThingsLoadingState(clearInFlight: Bool = false) {
        loadingMeshThingsNode = nil
        MeshThingsLoadTracker.activeToken = nil
        if clearInFlight { MeshThingsLoadTracker.inFlightNodes.removeAll() }
    }

    func setMeshExposeLocalPorts(_ enabled: Bool) async {
        guard config.settings.mesh.exposeLocalPorts != enabled else { return }
        config.settings.mesh.exposeLocalPorts = enabled
        persistConfig()
        recordAppLog(
            level: "info",
            message: "已更新本机服务共享设置（enabled=\(enabled)）",
            event: "mesh_setting_updated"
        )
        if isActive { await reloadRunningCoreIfNeeded() }
        if let selfNode = meshStatus?.primary?.selfNode,
           !selfNode.isRevoked,
           !selfNode.name.isEmpty
        {
            if enabled {
                await loadMeshNodeThings(nodeName: selfNode.name, silent: true)
            } else {
                meshNodeThings.removeValue(forKey: selfNode.name)
                if loadingMeshThingsNode == selfNode.name { clearMeshThingsLoadingState() }
            }
        }
        showToast(enabled ? "已开启本机服务共享" : "已关闭本机服务共享", style: .info)
    }

    func setMeshEnableDHT(_ enabled: Bool) async {
        guard config.settings.mesh.enableDHT != enabled else { return }
        config.settings.mesh.enableDHT = enabled
        persistConfig()
        recordAppLog(
            level: "info",
            message: "已更新无服务器穿透设置（enabled=\(enabled)）",
            event: "mesh_setting_updated"
        )
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
        showToast(enabled ? "已开启无服务器穿透" : "已关闭无服务器穿透", style: .info)
    }

    func toggleMeshExit(for node: MeshNodeView) async {
        if let existing = meshExitConfig(for: node) {
            await removeMeshExit(id: existing.id)
            return
        }
        await saveMeshExit(exitName: node.name, viaNode: "")
    }

    func saveMeshExit(exitName: String, viaNode: String, existingID: UUID? = nil) async {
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
        persistConfig()
        let viaDesc = effectiveVia.isEmpty ? "direct" : effectiveVia
        recordAppLog(
            level: "info",
            message: "已保存组网代理出口（exit=\(trimmedExit)，via=\(viaDesc)）",
            event: "mesh_exit_saved"
        )
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
        showToast(
            isUpdate
                ? "已更新「\(trimmedExit)」出口路径，可在「策略」页切换使用"
                : "已将「\(trimmedExit)」添加为代理出口，可在「策略」页切换使用",
            style: .success
        )
    }

    func removeMeshExit(id: UUID) async {
        let removedExit = config.settings.mesh.exits.first(where: { $0.id == id })
        config.settings.mesh.exits.removeAll { $0.id == id }
        config.disableOrphanedUserRules()
        persistConfig()
        recordAppLog(
            level: "info",
            message: "已移出组网代理出口（exit=\(removedExit?.exitNode ?? id.uuidString)）",
            event: "mesh_exit_removed"
        )
        if isActive {
            await reloadRunningCoreIfNeeded()
        }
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
