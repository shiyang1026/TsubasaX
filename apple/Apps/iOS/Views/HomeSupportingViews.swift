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
                        bannerStrip(for: banner)
                    }
                }
            } else if let banner = appState.activeHomeBanner() {
                bannerStrip(for: banner)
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

    @ViewBuilder
    private func bannerStrip(for banner: HomeBannerKind) -> some View {
        switch banner {
        case let .circuitBreakerTripped(remaining, _):
            OroActionBannerCard(
                style: .error,
                symbol: "bolt.slash.fill",
                title: "已暂停自动重连",
                detail: "冷却剩余 \(remaining)s",
                actionTitle: "重置",
                action: onRequestResetCircuit
            )
        case .crashDetected:
            OroActionBannerCard(
                style: .warning,
                symbol: "exclamationmark.triangle.fill",
                title: "上次连接异常中断",
                actionTitle: "诊断",
                action: onOpenDiagnostics,
                dismissAction: { appState.dismissAndResetCrashWarning() }
            )
        case .vpnPermissionDenied:
            OroActionBannerCard(
                style: .warning,
                symbol: "lock.shield.fill",
                title: "未授予系统 VPN 权限",
                actionTitle: "授权",
                action: { Task { await appState.connect() } }
            )
        case let .lastError(message):
            OroActionBannerCard(
                style: .error,
                symbol: "xmark.octagon.fill",
                title: "操作未完成",
                detail: message,
                actionTitle: "日志",
                action: {
                    appState.observabilitySegment = .logs
                    appState.selectedTab = .observability
                },
                dismissAction: { appState.lastErrorMessage = nil }
            )
        case .pendingConfigChanges:
            OroActionBannerCard(
                style: .info,
                symbol: "arrow.clockwise",
                title: "配置已更新",
                detail: "重连后生效",
                actionTitle: "重连",
                action: { Task { await appState.reconnectToApplyChanges() } }
            )
        case .ipcStale:
            OroActionBannerCard(
                style: .warning,
                symbol: "wifi.exclamationmark",
                title: "状态同步超时",
                actionTitle: "重连",
                action: { Task { await appState.reconnectToApplyChanges() } }
            )
        }
    }
}

struct QuickOutboundPickerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var selectionCounter = 0

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        NavigationStack {
            ScrollView {
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(defaultGroupMembers, id: \.self) { member in
                        Button {
                            selectionCounter += 1
                            Task {
                                await appState.selectOutbound(group: OroConstants.groupDefault, outbound: member)
                                dismiss()
                            }
                        } label: {
                            OroNodeGridTile(
                                name: OutboundDisplayName.displayName(for: member),
                                subtitle: tileSubtitle(for: member),
                                delayMS: appState.telemetry.nodeDelays[member],
                                isTesting: appState.telemetry.testingNodeTags.contains(member),
                                isSelected: member == appState.selectedDefaultMember,
                                isDisabled: !appState.isTunnelActive
                            )
                        }
                        .buttonStyle(OroCardPressButtonStyle())
                    }
                }
                .padding(OroSpacing.lg)
            }
            .background(OroPalette.canvasBackground(for: colorScheme))
            .navigationTitle("默认出口")
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.selection, trigger: selectionCounter)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await appState.testGroupDelay(groupTag: OroConstants.groupDefault) }
                    } label: {
                        Image(systemName: "speedometer")
                    }
                    .disabled(!appState.isTunnelActive)
                    .accessibilityLabel("测速")
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func tileSubtitle(for member: String) -> String {
        if appState.isTunnelActive,
           member == appState.selectedDefaultMember,
           !appState.telemetry.resolvedDefaultNode.isEmpty,
           appState.telemetry.resolvedDefaultNode != member
        {
            return OutboundDisplayName.displayName(for: appState.telemetry.resolvedDefaultNode)
        }
        if member == OroConstants.groupAuto {
            return "自动优选"
        }
        if member == OroConstants.groupFallback {
            return "自动故障转移"
        }
        if member == OroConstants.outboundDirect {
            return "直连网络"
        }
        if let node = appState.config.nodes.first(where: { $0.name == member }) {
            return node.transport.uppercased()
        }
        return "策略"
    }

    private var defaultGroupMembers: [String] {
        if appState.isTunnelActive,
           let group = appState.telemetry.groups.first(where: { $0.tag == OroConstants.groupDefault })
        {
            return group.all
        }
        let activeNames = appState.config.activeNodes.map(\.name)
        guard !activeNames.isEmpty else { return [OroConstants.outboundDirect] }
        return [OroConstants.groupAuto, OroConstants.groupFallback] + activeNames + [OroConstants.outboundDirect]
    }
}
