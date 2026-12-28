import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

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
            TsubasaXActionBannerCard(
                style: .error,
                symbol: "bolt.slash.fill",
                title: "已暂停自动重连",
                detail: "冷却剩余 \(remaining)s",
                actionTitle: "重置",
                action: onRequestResetCircuit
            )
        case .crashDetected:
            TsubasaXActionBannerCard(
                style: .warning,
                symbol: "exclamationmark.triangle.fill",
                title: "上次连接异常中断",
                actionTitle: "诊断",
                action: onOpenDiagnostics,
                dismissAction: { appState.dismissAndResetCrashWarning() }
            )
        case .vpnPermissionDenied:
            TsubasaXActionBannerCard(
                style: .warning,
                symbol: "lock.shield.fill",
                title: "未授予系统 VPN 权限",
                actionTitle: "授权",
                action: { Task { await appState.connect() } }
            )
        case let .lastError(message):
            TsubasaXActionBannerCard(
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
            TsubasaXActionBannerCard(
                style: .info,
                symbol: "arrow.clockwise",
                title: "配置已更新",
                detail: "重连后生效",
                actionTitle: "重连",
                action: { Task { await appState.reconnectToApplyChanges() } }
            )
        case .ipcStale:
            TsubasaXActionBannerCard(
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
                                await appState.selectOutbound(group: TsubasaXConstants.groupDefault, outbound: member)
                                dismiss()
                            }
                        } label: {
                            let logical = OutboundDisplayName.logicalTag(for: member)
                            let delayMS = appState.telemetry.nodeDelays[member]
                                ?? appState.telemetry.nodeDelays[logical]
                            TsubasaXNodeGridTile(
                                name: OutboundDisplayName.displayName(for: member),
                                subtitle: tileSubtitle(for: member),
                                delayMS: delayMS,
                                isTesting: appState.telemetry.testingNodeTags.contains(member),
                                isSelected: member == appState.selectedDefaultMember,
                                isDisabled: !appState.isTunnelActive
                            )
                        }
                        .buttonStyle(TsubasaXCardPressButtonStyle())
                    }
                }
                .padding(TsubasaXSpacing.lg)
            }
            .background(TsubasaXPalette.canvasBackground(for: colorScheme))
            .navigationTitle("默认出口")
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.selection, trigger: selectionCounter)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        Task { await appState.testGroupDelay(groupTag: TsubasaXConstants.groupDefault) }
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
        let logicalMember = OutboundDisplayName.logicalTag(for: member)
        let resolvedLogical = OutboundDisplayName.logicalTag(for: appState.telemetry.resolvedDefaultNode)
        if appState.isTunnelActive,
           member == appState.selectedDefaultMember,
           !resolvedLogical.isEmpty,
           resolvedLogical != logicalMember
        {
            return OutboundDisplayName.displayName(for: resolvedLogical)
        }
        if member == TsubasaXConstants.groupAuto {
            return "自动优选"
        }
        if member == TsubasaXConstants.groupFallback {
            return "自动故障转移"
        }
        if member == TsubasaXConstants.outboundDirect {
            return "直连网络"
        }
        if let node = appState.config.nodes.first(where: { $0.name == logicalMember }) {
            if let lookSummary = AppStrings.nodeLookSummary(
                look: node.look,
                sni: node.sni,
                language: appState.config.settings.language
            ) {
                return "\(node.transport.uppercased()) · \(lookSummary)"
            }
            return node.transport.uppercased()
        }
        return "策略"
    }

    private var defaultGroupMembers: [String] {
        if appState.isTunnelActive,
           let group = appState.telemetry.groups.first(where: { $0.tag == TsubasaXConstants.groupDefault })
        {
            return group.all
        }
        let activeNames = appState.config.activeNodes.map(\.name)
        guard !activeNames.isEmpty else { return [TsubasaXConstants.outboundDirect] }
        return [TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback] + activeNames +
            [TsubasaXConstants.outboundDirect]
    }
}
