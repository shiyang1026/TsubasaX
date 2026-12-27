import Foundation
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

extension MacAppState {
    func selectGroupMember(groupTag: String, memberTag: String, force: Bool = false) async {
        guard let client = controlClient, isActive else {
            config.selectedMembers[groupTag] = memberTag
            persistConfig()
            return
        }
        recordAppLog(
            level: "info",
            message: "发起出口切换（group=\(groupTag)，target=\(memberTag)，force=\(force)）",
            event: "selector_switch_started"
        )
        do {
            let response = try await client.switchSelectorMember(
                SelectorSwitchRequest(group: groupTag, target: memberTag, prewarm: !force, force: force)
            )
            if response.switched {
                config.selectedMembers[groupTag] = memberTag
                persistConfig()
                if case .forceSwitchOutbound = actionBanner?.kind {
                    actionBanner = nil
                }
                groups = await (try? client.fetchGroups()) ?? groups
                recordAppLog(
                    level: "info",
                    message: "出口切换完成（group=\(groupTag)，target=\(memberTag)，prewarmed=\(response.prewarmed)）",
                    event: "selector_switch_succeeded"
                )
                showToast("\(groupTag) 已切换至 \(memberTag)", style: .info)
            } else {
                groups = await (try? client.fetchGroups()) ?? groups
                let safeReason = TsubasaXLogging.redactText(response.reason)
                recordAppLog(
                    level: "warn",
                    message: "目标节点预握手失败，已保留原出口（group=\(groupTag)，target=\(memberTag)，reason=\(safeReason)）",
                    event: "selector_switch_prewarm_failed"
                )
                let detail = safeReason.isEmpty
                    ? "目标「\(memberTag)」握手超时或不可达，可保持当前连接或强制切换。"
                    : "目标「\(memberTag)」暂不可达（\(safeReason)），可保持当前连接或强制切换。"
                actionBanner = MacActionBanner(
                    kind: .forceSwitchOutbound(groupTag: groupTag, memberTag: memberTag),
                    style: .warning,
                    title: "目标节点暂不可达，已保持当前连接",
                    detail: detail,
                    actionTitle: "强制切换"
                )
            }
        } catch let apiError as ControlAPIError where apiError.isRouteUnavailable {
            await fallbackLegacySelectGroupMember(client: client, groupTag: groupTag, memberTag: memberTag)
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "error",
                message: "出口切换失败（group=\(groupTag)，target=\(memberTag)）：\(safeErr)",
                event: "selector_switch_failed"
            )
            presentError(error, context: "切换出口失败")
        }
    }

    private func fallbackLegacySelectGroupMember(
        client: ControlAPIClient,
        groupTag: String,
        memberTag: String
    ) async {
        do {
            try await client.selectGroupMember(groupTag: groupTag, memberTag: memberTag)
            config.selectedMembers[groupTag] = memberTag
            persistConfig()
            groups = await (try? client.fetchGroups()) ?? groups
            recordAppLog(
                level: "info",
                message: "已回退兼容接口完成出口切换（group=\(groupTag)，target=\(memberTag)）",
                event: "selector_switch_fallback_legacy"
            )
            showToast("\(groupTag) 已切换至 \(memberTag)", style: .info)
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "error",
                message: "兼容接口切换出口失败（group=\(groupTag)，target=\(memberTag)）：\(safeErr)",
                event: "selector_switch_failed"
            )
            presentError(error, context: "切换出口失败")
        }
    }

    func closeConnections(ids: [String], processName: String) async {
        guard let client = controlClient, !ids.isEmpty else { return }
        var closedIDs = Set<String>()
        var lastError: (any Error)?
        for id in ids {
            do {
                try await client.closeConnection(id: id)
                closedIDs.insert(id)
            } catch {
                lastError = error
            }
        }
        if !closedIDs.isEmpty {
            connectionsStore.connections.removeAll { closedIDs.contains($0.id) }
            if let selected = connectionsStore.selectedConnectionID, closedIDs.contains(selected) {
                connectionsStore.selectedConnectionID = nil
            }
            recordAppLog(
                level: "info",
                message: "已按应用断开活跃连接（process=\(processName)，closed=\(closedIDs.count)/\(ids.count)）",
                event: "connections_closed_by_process"
            )
            showToast("已断开「\(processName)」的 \(closedIDs.count) 条连接", style: .info)
        }
        if let lastError {
            let safeErr = TsubasaXLogging.redactText(lastError.localizedDescription)
            recordAppLog(
                level: "warn",
                message: "按应用断开部分连接失败（process=\(processName)）：\(safeErr)",
                event: "connections_close_by_process_failed"
            )
            if closedIDs.isEmpty {
                presentError(lastError, context: "断开应用连接失败")
            }
        }
    }
}
