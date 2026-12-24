import OroDesignSystem
import OroShared
import SwiftUI

struct HomePriorityBannerSlot: View {
    @Environment(AppState.self) private var appState
    @State private var circuitCountdownActive = false
    let onOpenDiagnostics: @MainActor () -> Void
    let onRequestResetCircuit: @MainActor () -> Void

    var body: some View {
        Group {
            if circuitCountdownActive {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    if let banner = appState.activeHomeBanner(at: context.date) {
                        bannerCard(for: banner)
                    }
                }
            } else if let banner = appState.activeHomeBanner() {
                bannerCard(for: banner)
            }
        }
        .task(id: appState.crashHistory.circuitTrippedUntil) {
            guard let until = appState.crashHistory.circuitTrippedUntil else {
                circuitCountdownActive = false
                return
            }
            let remaining = until.timeIntervalSinceNow
            guard remaining > 0 else {
                circuitCountdownActive = false
                return
            }
            circuitCountdownActive = true
            try? await Task.sleep(for: .seconds(remaining + 0.25))
            if !Task.isCancelled {
                circuitCountdownActive = false
            }
        }
    }

    private func bannerCard(for banner: HomeBannerKind) -> some View {
        OroSurfaceCard {
            switch banner {
            case let .circuitBreakerTripped(remaining, summary):
                circuitBreakerBanner(remaining: remaining, summary: summary)
            case let .crashDetected(summary):
                crashDetectedBanner(summary: summary)
            case .vpnPermissionDenied:
                vpnPermissionBanner
            case let .lastError(message):
                lastErrorBanner(message: message)
            case .pendingConfigChanges:
                pendingChangesBanner
            case .ipcStale:
                ipcStaleBanner
            case .recovering:
                OroNoticeBanner(
                    style: .info,
                    title: "正在恢复网络连接",
                    message: "检测到网络切换或设备唤醒，正在重新建立代理链路。"
                )
            case let .degraded(isTCPFallback):
                degradedBanner(isTCPFallback: isTCPFallback)
            case let .notice(message):
                OroNoticeBanner(
                    style: .info,
                    title: "提示",
                    message: message,
                    actionTitle: "知道了",
                    action: { appState.bannerMessage = nil }
                )
            }
        }
    }

    private func circuitBreakerBanner(remaining: Int, summary: String) -> some View {
        OroNoticeBanner(
            style: .error,
            title: "已暂停自动重连（冷却剩余 \(remaining) 秒）",
            message: summary,
            actionTitle: "导出诊断包",
            action: onOpenDiagnostics,
            secondaryActionTitle: "重置熔断状态",
            secondaryAction: onRequestResetCircuit
        )
    }

    private func crashDetectedBanner(summary: String) -> some View {
        OroNoticeBanner(
            style: .warning,
            title: "上次连接异常中断",
            message: summary,
            actionTitle: "导出诊断包",
            action: onOpenDiagnostics,
            secondaryActionTitle: "忽略",
            secondaryAction: { appState.dismissAndResetCrashWarning() }
        )
    }

    private var vpnPermissionBanner: some View {
        OroNoticeBanner(
            style: .warning,
            title: "需要系统 VPN 权限",
            message: "请重新发起授权并在系统弹窗中点击“允许”；如仍无法开启，请前往“设置 -> 通用 -> VPN 与设备管理”确认配置状态。",
            actionTitle: "重新申请",
            action: { Task { await appState.connect() } }
        )
    }

    private func lastErrorBanner(message: String) -> some View {
        OroNoticeBanner(
            style: .error,
            title: "操作未完成",
            message: message,
            actionTitle: "查看日志",
            action: {
                appState.observabilitySegment = .logs
                appState.selectedTab = .observability
            },
            secondaryActionTitle: "忽略",
            secondaryAction: { appState.lastErrorMessage = nil }
        )
    }

    private var pendingChangesBanner: some View {
        OroNoticeBanner(
            style: .warning,
            title: "配置已更新，待重新连接",
            message: "应用最新节点、规则或网络设置需要重新建立代理连接（网络将短暂中断）。",
            actionTitle: "应用并重连",
            action: { Task { await appState.reconnectToApplyChanges() } }
        )
    }

    private var ipcStaleBanner: some View {
        OroNoticeBanner(
            style: .warning,
            title: "状态同步暂时超时",
            message: "系统隧道仍在运行，但界面暂未收到最新状态回报。可尝试重新连接恢复同步。",
            actionTitle: "重新连接",
            action: { Task { await appState.reconnectToApplyChanges() } }
        )
    }

    private func degradedBanner(isTCPFallback: Bool) -> some View {
        OroNoticeBanner(
            style: .warning,
            title: isTCPFallback ? "当前以兼容模式运行" : "当前网络出现波动",
            message: isTCPFallback
                ? "当前网络环境可能限制了高速传输，已自动切换为兼容模式。"
                : "当前节点丢包率偏高，建议切换至其他节点。",
            actionTitle: "查看链路详情",
            action: {
                appState.observabilitySegment = .overview
                appState.selectedTab = .observability
            }
        )
    }
}

struct QuickOutboundPickerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    @State private var selectionCounter = 0

    var body: some View {
        NavigationStack {
            List {
                ForEach(defaultGroupMembers, id: \.self) { member in
                    Button {
                        selectionCounter += 1
                        Task {
                            await appState.selectOutbound(group: OroConstants.groupDefault, outbound: member)
                            dismiss()
                        }
                    } label: {
                        HStack(spacing: OroSpacing.sm) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(OutboundDisplayName.displayName(for: member))
                                    .foregroundStyle(.primary)
                                if let subtitle = resolvedSubtitle(for: member) {
                                    Text(subtitle)
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if appState.telemetry.testingNodeTags.contains(member)
                                || appState.telemetry.nodeDelays[member] != nil
                            {
                                LatencyBadgeView(
                                    delayMS: appState.telemetry.nodeDelays[member],
                                    isTesting: appState.telemetry.testingNodeTags.contains(member)
                                )
                            }
                            if member == appState.selectedDefaultMember {
                                Image(systemName: "checkmark")
                                    .foregroundStyle(Color.accentColor)
                                    .fontWeight(.semibold)
                            }
                        }
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("切换默认出口")
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.selection, trigger: selectionCounter)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await appState.testGroupDelay(groupTag: OroConstants.groupDefault) }
                    } label: {
                        Label("测速", systemImage: "speedometer")
                    }
                    .disabled(!appState.isTunnelActive)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func resolvedSubtitle(for member: String) -> String? {
        guard appState.isTunnelActive,
              member == appState.selectedDefaultMember,
              !appState.telemetry.resolvedDefaultNode.isEmpty,
              appState.telemetry.resolvedDefaultNode != member
        else {
            return nil
        }
        return "当前实际节点：\(OutboundDisplayName.displayName(for: appState.telemetry.resolvedDefaultNode))"
    }

    private var defaultGroupMembers: [String] {
        if let group = appState.telemetry.groups.first(where: { $0.tag == OroConstants.groupDefault }) {
            return group.all
        }
        let activeNames = appState.config.activeNodes.map(\.name)
        guard !activeNames.isEmpty else { return [OroConstants.outboundDirect] }
        return [OroConstants.groupAuto, OroConstants.groupFallback] + activeNames + [OroConstants.outboundDirect]
    }
}
