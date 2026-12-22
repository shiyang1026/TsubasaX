import OroDesignSystem
import OroShared
import SwiftUI
import UIKit

struct HomeTabView: View {
    @Environment(AppState.self) private var appState
    @State private var showOutboundSheet = false

    var body: some View {
        NavigationStack {
            List {
                HomeAlertSections()
                HomeHeroSection()
                HomeRoutingSection(showOutboundSheet: $showOutboundSheet)
                HomeTrafficSection()
                HomeLinkQualitySection()
            }
            .listStyle(.insetGrouped)
            .navigationTitle("Oro Proxy")
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    HomeStatusToolbarPill()
                }
            }
            .sheet(isPresented: $showOutboundSheet) {
                QuickOutboundPickerSheet()
                    .environment(appState)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
        }
    }
}

private struct HomeStatusToolbarPill: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        StatusPillView(
            state: appState.lifecycleState,
            isTCPFallback: appState.isTCPFallbackActive
        )
    }
}

private struct HomeAlertSections: View {
    @Environment(AppState.self) private var appState
    @Environment(\.openURL) private var openURL

    var body: some View {
        pendingChangesSection
        missingNodesSection
        vpnPermissionSection
        crashWarningSection
        lastErrorSection
        bannerSection
    }

    @ViewBuilder
    private var pendingChangesSection: some View {
        if appState.hasPendingConfigChanges, appState.isTunnelActive {
            Section {
                OroNoticeBanner(
                    style: .warning,
                    title: "运行配置已变更",
                    message: "节点、规则或网络参数将在重新连接隧道后生效。",
                    actionTitle: "立即重连应用"
                ) {
                    Task { await appState.reconnectToApplyChanges() }
                }
            }
        }
    }

    @ViewBuilder
    private var missingNodesSection: some View {
        if !appState.config.hasActiveNodes {
            Section {
                OroNoticeBanner(
                    style: .info,
                    title: "尚未导入代理节点",
                    message: "支持导入 oro-control 远端订阅 URL、tsubasa:// 单链接或手工填写节点配置。",
                    actionTitle: "开始导入"
                ) {
                    appState.showOnboarding = true
                }
            }
        }
    }

    @ViewBuilder
    private var vpnPermissionSection: some View {
        if appState.vpnPermissionDenied {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    OroNoticeBanner(
                        style: .warning,
                        title: "系统 VPN 权限未开启",
                        message: "您拒绝了系统 VPN 配置权限或在系统设置中移除了配置。重新授权后即可恢复连接。"
                    )
                    HStack(spacing: 10) {
                        Button("重新申请 VPN 权限") {
                            Task { await appState.connect() }
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)
                        .disabled(appState.isTransitioning)

                        Button("打开系统设置") {
                            if let url = URL(string: UIApplication.openSettingsURLString) {
                                openURL(url)
                            }
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var crashWarningSection: some View {
        if let crashSummary = appState.crashWarningSummary {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    OroNoticeBanner(
                        style: .error,
                        title: "检测到扩展异常退出",
                        message: crashSummary
                    )
                    HStack(spacing: 10) {
                        Button("清除告警并允许重连") {
                            appState.dismissAndResetCrashWarning()
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.small)

                        if let url = appState.exportedDiagnosticURL {
                            ShareLink(item: url) {
                                Label("分享诊断包", systemImage: "square.and.arrow.up")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)

                            Button {
                                Task { await appState.exportDiagnosticBundleAsync() }
                            } label: {
                                Image(systemName: "arrow.clockwise")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(appState.isExportingDiagnostic)
                            .accessibilityLabel("重新生成诊断包")
                        } else {
                            Button(appState.isExportingDiagnostic ? "正在生成…" : "生成脱敏诊断包") {
                                Task { await appState.exportDiagnosticBundleAsync() }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(appState.isExportingDiagnostic)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var lastErrorSection: some View {
        if let lastError = appState.lastErrorMessage, !appState.vpnPermissionDenied {
            Section {
                VStack(alignment: .leading, spacing: 10) {
                    OroNoticeBanner(
                        style: .error,
                        title: "操作未完成",
                        message: lastError
                    )
                    HStack(spacing: 10) {
                        Button("查看日志") {
                            appState.observabilitySegment = .logs
                            appState.selectedTab = .observability
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("忽略") {
                            appState.lastErrorMessage = nil
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var bannerSection: some View {
        if let banner = appState.bannerMessage {
            Section {
                OroNoticeBanner(
                    style: .info,
                    title: "系统提示",
                    message: banner,
                    actionTitle: "知道了"
                ) {
                    appState.bannerMessage = nil
                }
            }
        }
    }
}

private struct HomeHeroSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var toggleTapCounter = 0

    var body: some View {
        let statusTint = appState.isTunnelActive
            ? OroPalette.statusColor(for: appState.lifecycleState, colorScheme: colorScheme)
            : OroPalette.accent(for: colorScheme)

        Section {
            VStack(alignment: .leading, spacing: 14) {
                HStack(spacing: 14) {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(appState.isTunnelActive ? "代理隧道运行中" : "代理隧道已停止")
                            .font(.title3.weight(.semibold))
                        Text(heroSubtitle)
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .contentTransition(.numericText())
                    }
                    Spacer(minLength: 8)
                    powerButton(tint: statusTint)
                }

                if appState.isTunnelActive {
                    Divider()
                    HStack(spacing: 12) {
                        heroStat(
                            label: "当前出口",
                            value: appState.currentSelectedDefaultOutbound
                        )
                        Spacer(minLength: 6)
                        if let rtt = appState.coreStatus.primaryTsubasaTelemetry?.rttMS, rtt > 0 {
                            heroStat(
                                label: "实时 RTT",
                                value: String(format: "%.0f ms", rtt)
                            )
                            Spacer(minLength: 6)
                        }
                        if let since = appState.connectedSince {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("已连接")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                                Text(since, style: .timer)
                                    .font(.footnote.monospacedDigit().weight(.semibold))
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 6)
                        }
                        heroStat(
                            label: "活跃连接",
                            value: "\(appState.coreStatus.activeConnections)"
                        )
                    }
                }
            }
            .padding(.vertical, 6)
            .listRowBackground(heroBackground(tint: statusTint))
            .animation(reduceMotion ? nil : .snappy(duration: 0.28), value: appState.isTunnelActive)
        }
    }

    private func powerButton(tint: Color) -> some View {
        Button {
            toggleTapCounter += 1
            Task { await appState.toggleConnection() }
        } label: {
            Group {
                if appState.isTransitioning {
                    ProgressView()
                        .tint(.white)
                } else {
                    Image(systemName: appState.isTunnelActive ? "stop.fill" : "power")
                        .font(.title3.weight(.bold))
                        .contentTransition(.symbolEffect(.replace))
                }
            }
            .frame(width: 56, height: 56)
        }
        .buttonStyle(.borderedProminent)
        .tint(tint)
        .clipShape(Circle())
        .shadow(
            color: tint.opacity(colorScheme == .dark ? 0.32 : 0.22),
            radius: appState.isTunnelActive ? 10 : 6,
            y: 3
        )
        .disabled(appState.isTransitioning)
        .sensoryFeedback(.impact(weight: .medium), trigger: toggleTapCounter)
        .accessibilityLabel(appState.isTunnelActive ? "断开代理" : "连接代理")
    }

    @ViewBuilder
    private func heroBackground(tint: Color) -> some View {
        if appState.isTunnelActive || appState.isTransitioning {
            ZStack {
                Color(.secondarySystemGroupedBackground)
                LinearGradient(
                    colors: [tint.opacity(colorScheme == .dark ? 0.16 : 0.10), .clear],
                    startPoint: .topTrailing,
                    endPoint: .bottomLeading
                )
            }
        } else {
            Color(.secondarySystemGroupedBackground)
        }
    }

    private func heroStat(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(label)
                .font(.caption2)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.footnote.monospacedDigit().weight(.semibold))
                .contentTransition(.numericText())
                .lineLimit(1)
        }
    }

    private var heroSubtitle: String {
        let modeTitle = appState.config.settings.outboundMode.displayTitle
        if appState.isTunnelActive {
            let stateTitle = appState.lifecycleState.displayTitle(isTCPFallback: appState.isTCPFallbackActive)
            return "\(modeTitle) · \(stateTitle)"
        }
        return "已配置 \(appState.config.activeNodes.count) 个可用节点 · \(modeTitle)"
    }
}

private struct HomeRoutingSection: View {
    @Environment(AppState.self) private var appState
    @Binding var showOutboundSheet: Bool

    var body: some View {
        Section("路由与出口") {
            Picker("出站模式", selection: outboundModeBinding) {
                ForEach(OutboundMode.allCases) { mode in
                    Text(mode.shortTitle).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .sensoryFeedback(.selection, trigger: appState.config.settings.outboundMode)

            Button {
                showOutboundSheet = true
            } label: {
                HStack {
                    Label("当前默认出口", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(routingExitLabel)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let delay = appState.nodeDelays[appState.currentSelectedDefaultOutbound] {
                        LatencyBadgeView(delayMS: delay)
                    }
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }

    private var routingExitLabel: String {
        let member = appState.selectedDefaultMember
        let resolved = appState.resolvedDefaultNode
        if appState.isTunnelActive, !resolved.isEmpty, resolved != member {
            return "\(member) · \(resolved)"
        }
        return member
    }

    private var outboundModeBinding: Binding<OutboundMode> {
        Binding(
            get: { appState.config.settings.outboundMode },
            set: { newMode in
                Task { await appState.setOutboundMode(newMode) }
            }
        )
    }
}

private struct HomeTrafficSection: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Section("实时速率") {
            TrafficRateChartCard(
                samples: appState.trafficSamples,
                uploadTotal: UInt64(max(0, appState.coreStatus.uploadTotal)),
                downloadTotal: UInt64(max(0, appState.coreStatus.downloadTotal))
            )
        }
    }
}

private struct HomeLinkQualitySection: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        Section("链路观测") {
            TsubasaQualityCard(
                telemetry: appState.coreStatus.primaryTsubasaTelemetry,
                memoryStats: appState.coreStatus.memory
            )
        }
    }
}

private struct QuickOutboundPickerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                ForEach(defaultGroupMembers, id: \.self) { member in
                    Button {
                        Task {
                            await appState.selectOutbound(group: OroConstants.groupDefault, outbound: member)
                            dismiss()
                        }
                    } label: {
                        HStack {
                            Text(member)
                                .foregroundStyle(.primary)
                            Spacer()
                            if let delay = appState.nodeDelays[member] {
                                LatencyBadgeView(delayMS: delay)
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
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private var defaultGroupMembers: [String] {
        if let group = appState.groups.first(where: { $0.tag == OroConstants.groupDefault }) {
            return group.all
        }
        let activeNames = appState.config.activeNodes.map(\.name)
        guard !activeNames.isEmpty else { return [OroConstants.outboundDirect] }
        return [OroConstants.groupAuto, OroConstants.groupFallback] + activeNames + [OroConstants.outboundDirect]
    }
}
