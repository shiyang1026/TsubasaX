import Foundation
import TsubasaXShared

extension AppState {
    func selectOutbound(group: String, outbound: String, force: Bool = false) async {
        guard isTunnelActive else {
            applySelectedMemberLocally(group: group, outbound: outbound)
            return
        }
        recordAppLog(
            level: "info",
            event: "selector_switch_started",
            message: "发起出口切换",
            context: ["group": group, "target": outbound, "force": "\(force)"]
        )
        do {
            let payloadData = try JSONEncoder().encode(
                SelectorSwitchRequest(group: group, target: outbound, prewarm: !force, force: force)
            )
            let payloadJSON = String(data: payloadData, encoding: .utf8) ?? "{}"
            let response = try await tunnelClient.sendMessage(
                .controlRoute(method: "POST", path: "/tsubasax/selector/switch", payloadJSON: payloadJSON),
                timeoutSeconds: 12.0
            )
            let decoded = try JSONDecoder().decode(
                SelectorSwitchResponse.self,
                from: Data((response.payloadJSON ?? "{}").utf8)
            )
            if decoded.switched {
                applySelectedMemberLocally(group: group, outbound: outbound)
                pendingForceSwitch = nil
                await refreshGroups()
                await pollStatusOnce()
                recordAppLog(
                    level: "info",
                    event: "selector_switch_succeeded",
                    message: "出口切换完成",
                    context: ["group": group, "target": outbound, "prewarmed": "\(decoded.prewarmed)"]
                )
            } else {
                await refreshGroups()
                let safeReason = TsubasaXLogging.redactText(decoded.reason)
                recordAppLog(
                    level: "warn",
                    event: "selector_switch_prewarm_failed",
                    message: "目标节点预握手失败，已保留原出口",
                    context: ["group": group, "target": outbound, "reason": safeReason]
                )
                pendingForceSwitch = PendingForceSwitch(
                    group: group,
                    target: outbound,
                    previous: decoded.previous,
                    reason: safeReason
                )
            }
        } catch {
            if isLegacySwitchRouteMissing(error) {
                await fallbackLegacySelectOutbound(group: group, outbound: outbound)
                return
            }
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "error",
                event: "selector_switch_failed",
                message: "出口切换失败：\(safeErr)",
                context: ["group": group, "target": outbound]
            )
            lastErrorMessage = safeErr
        }
    }

    func confirmForceSwitch(_ pending: PendingForceSwitch) async {
        pendingForceSwitch = nil
        recordAppLog(
            level: "info",
            event: "selector_switch_force_requested",
            message: "用户确认强制切换出口",
            context: ["group": pending.group, "target": pending.target]
        )
        await selectOutbound(group: pending.group, outbound: pending.target, force: true)
    }

    func closeConnections(ids: [String], processName: String) async {
        guard isTunnelActive, !ids.isEmpty else { return }
        var closed = 0
        var lastError: String?
        for id in ids {
            do {
                _ = try await tunnelClient.sendMessage(AppMessageRequest(action: .closeConnection, connectionID: id))
                closed += 1
            } catch {
                lastError = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
        await refreshConnections()
        if closed > 0 {
            recordAppLog(
                level: "info",
                event: "connections_closed_by_process",
                message: "已按应用断开活跃连接",
                context: ["process": processName, "closed": "\(closed)", "total": "\(ids.count)"]
            )
            showToast("已断开「\(processName)」的 \(closed) 条连接", style: .info)
        }
        if let lastError {
            recordAppLog(
                level: "warn",
                event: "connections_close_by_process_failed",
                message: "按应用断开部分连接失败：\(lastError)",
                context: ["process": processName]
            )
            if closed == 0 {
                lastErrorMessage = lastError
            }
        }
    }

    private func applySelectedMemberLocally(group: String, outbound: String) {
        config.selectedMembers[group] = outbound
        if group == TsubasaXConstants.groupDefault, selectedDefaultMember != outbound {
            selectedDefaultMember = outbound
        }
        saveConfig()
    }

    private func fallbackLegacySelectOutbound(group: String, outbound: String) async {
        do {
            _ = try await tunnelClient.sendMessage(.selectOutbound(group: group, outbound: outbound))
            applySelectedMemberLocally(group: group, outbound: outbound)
            await refreshGroups()
            await pollStatusOnce()
            recordAppLog(
                level: "info",
                event: "selector_switch_fallback_legacy",
                message: "已回退兼容接口完成出口切换",
                context: ["group": group, "target": outbound]
            )
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            recordAppLog(
                level: "error",
                event: "selector_switch_failed",
                message: "兼容接口切换出口失败：\(safeErr)",
                context: ["group": group, "target": outbound]
            )
            lastErrorMessage = safeErr
        }
    }

    private func isLegacySwitchRouteMissing(_ error: any Error) -> Bool {
        let lower = error.localizedDescription.lowercased()
        return lower.contains("404")
            || lower.contains("not found")
            || lower.contains("method not allowed")
            || lower.contains("unsupported")
    }
}
