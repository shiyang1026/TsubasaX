import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct OverviewView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let appState: MacAppState
    let telemetry: MacTelemetryStore
    @State private var showTelemetryDetails = false

    var body: some View {
        MacPageScaffold(title: MacNavigationTab.overview.title) {
            toolbar
        } content: {
            ScrollView {
                VStack(spacing: 14) {
                    if appState.shouldShowFakeTCPPrivilegeBanner {
                        fakeTCPPrivilegeBanner
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    }

                    HStack(alignment: .top, spacing: 14) {
                        statusControlCard
                            .frame(maxHeight: .infinity)
                        topologyCard
                            .frame(maxHeight: .infinity)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    if appState.isActive, showTelemetryDetails, let detailTelemetry = telemetry.tsubasaTelemetry {
                        MacTsubasaTelemetryDetailsCard(telemetry: detailTelemetry)
                            .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                    }

                    activitySection

                    HStack(alignment: .top, spacing: 14) {
                        OverviewQuickOutboundCard(appState: appState)
                            .frame(maxHeight: .infinity)
                        OverviewLocalAccessCard(appState: appState)
                            .frame(maxHeight: .infinity)
                    }
                    .fixedSize(horizontal: false, vertical: true)

                    OverviewServiceProbeCard(appState: appState)
                }
                .padding(.horizontal, MacLayout.pageHorizontalPadding)
                .padding(.top, 2)
                .padding(.bottom, MacLayout.pageBottomPadding)
                .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: showTelemetryDetails)
                .animation(
                    reduceMotion ? nil : .snappy(duration: 0.24),
                    value: appState.shouldShowFakeTCPPrivilegeBanner
                )
            }
            .scrollIndicators(.automatic)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            MacGlassSegmented(
                options: OutboundMode.allCases,
                selection: appState.activeOutboundMode,
                title: \.shortTitle,
                onSelect: { mode in
                    Task { await appState.switchOutboundMode(mode) }
                }
            )
            MacGlassIconGroup(height: 30, horizontalPadding: 5) {
                MacGlassIconButton(systemImage: "arrow.clockwise", help: "刷新订阅 (⌘R)") {
                    Task { await appState.refreshAllSubscriptions() }
                }
                .disabled(appState.isRefreshingSubscriptions)
                MacGlassIconButton(systemImage: "wrench.and.screwdriver", help: "修复网络 (⌘⇧F)") {
                    Task { await appState.repairNetwork() }
                }
            }
        }
    }

    private var topologyCard: some View {
        MacRouteTopologyCard(
            isActive: appState.isActive,
            canSpeedTest: appState.config.hasActiveNodes,
            outboundMode: appState.activeOutboundMode,
            outboundLabel: appState.defaultGroupSelectedLabel,
            resolvedNodeName: appState.resolvedDefaultNodeName,
            telemetry: telemetry.tsubasaTelemetry,
            linkHealth: telemetry.linkHealth,
            isTesting: appState.isTestingAllNodes,
            showTelemetryDetails: $showTelemetryDetails,
            onSpeedTest: {
                Task { await appState.testAllNodesDelay() }
            }
        )
    }

    @ViewBuilder
    private var activitySection: some View {
        if !appState.isActive, let summary = appState.lastSession {
            MacLastSessionCard(summary: summary)
        } else {
            MacActivityPulseCard(
                samples: telemetry.samples,
                downloadTotal: telemetry.downloadTotal,
                uploadTotal: telemetry.uploadTotal,
                activeConnections: telemetry.activeConnectionsCount,
                isActive: appState.isActive,
                onOpenConnections: {
                    appState.activeTab = .connections
                }
            )
        }
    }
}

extension OverviewView {
    private var fakeTCPPrivilegeBanner: some View {
        let lang = appState.config.settings.language
        let fakeTCPCount = appState.fakeTCPActiveNodeNames.count
        let warningTint = MacPalette.warning(scheme)
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)

        return HStack(spacing: 12) {
            TsubasaXIconBadge("exclamationmark.triangle.fill", tint: warningTint, size: 28, style: .soft)

            VStack(alignment: .leading, spacing: 2) {
                Text(MacFakeTCPRequirement.bannerTitle(language: lang))
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .lineLimit(1)
                Text(
                    MacFakeTCPRequirement.bannerDetail(
                        language: lang,
                        nodeCount: fakeTCPCount,
                        isActive: appState.isActive
                    )
                )
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 8)

            Button {
                Task { await appState.enablePrivilegedServiceAndRetry() }
            } label: {
                Text(MacFakeTCPRequirement.bannerActionTitle(language: lang))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(warningTint)
                    .padding(.horizontal, 11)
                    .frame(height: 26)
                    .background(
                        warningTint.opacity(scheme == .dark ? 0.20 : 0.12),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(warningTint.opacity(0.32), lineWidth: 0.6)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(MacPressableStyle())
            .disabled(appState.isTransitioning)
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 11)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MacPalette.cardSurface(scheme), in: shape)
        .overlay(
            shape.strokeBorder(warningTint.opacity(scheme == .dark ? 0.36 : 0.28), lineWidth: 0.85)
        )
        .shadow(color: scheme == .dark ? .clear : Color.black.opacity(0.03), radius: 6, y: 2)
    }

    private var statusControlCard: some View {
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                HStack(alignment: .center, spacing: 12) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 8) {
                            statusHeadline
                            if appState.isActive, let indicator = appState.channelIndicator {
                                TsubasaXStatusPill(
                                    indicator.title,
                                    symbol: appState.isTCPFallback
                                        ? "exclamationmark.triangle.fill"
                                        : "bolt.shield.fill",
                                    tint: indicator.tint(for: scheme)
                                )
                            }
                        }
                        HStack(spacing: 6) {
                            statusGlyph
                            Text(statusSubtitle)
                                .font(.system(size: 12).monospacedDigit())
                                .foregroundStyle(MacPalette.secondaryText(scheme))
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
                    powerButton
                }

                Spacer(minLength: 4)

                HStack(spacing: 8) {
                    HStack(spacing: 5) {
                        Image(systemName: appState.activeInboundMode == .tun ? "shield.lefthalf.filled" : "network")
                            .font(.system(size: 11))
                            .foregroundStyle(MacPalette.tertiaryText(scheme))
                        Text("入站模式")
                            .font(.system(size: 12, weight: .medium))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                    }
                    Spacer(minLength: 8)
                    MacInlineSegmented(
                        options: [DesktopInboundMode.systemProxy, .tun],
                        selection: appState.activeInboundMode,
                        isDisabled: appState.isTransitioning,
                        title: { $0 == .tun ? "TUN 接管" : "系统代理" },
                        onSelect: { mode in
                            Task { await appState.switchInboundMode(mode) }
                        }
                    )
                }
            }
        }
    }

    @ViewBuilder
    private var statusHeadline: some View {
        let font = Font.system(size: 24, weight: .semibold).monospacedDigit()
        Group {
            if appState.isActive, let since = appState.connectedSince {
                if appState.isMainWindowVisible {
                    TimelineView(.periodic(from: since, by: 1)) { context in
                        Text(
                            verbatim: DesktopElapsedFormat.clock(
                                seconds: Int(context.date.timeIntervalSince(since))
                            )
                        )
                        .contentTransition(.numericText())
                    }
                } else {
                    Text(verbatim: DesktopElapsedFormat.clock(seconds: Int(Date().timeIntervalSince(since))))
                }
            } else if appState.isTransitioning {
                Text(appState.lifecycleState.displayTitle(isTCPFallback: appState.isTCPFallback))
            } else {
                Text(appState.config.canStartCore ? "就绪" : "未配置")
            }
        }
        .font(font)
        .foregroundStyle(MacPalette.primaryText(scheme))
        .lineLimit(1)
    }

    @ViewBuilder
    private var statusGlyph: some View {
        if appState.isActive {
            Image(systemName: appState.lifecycleState.symbolName(isTCPFallback: appState.isTCPFallback))
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(TsubasaXPalette.statusColor(for: appState.lifecycleState, colorScheme: scheme))
        } else {
            Circle()
                .fill(appState.isTransitioning ? MacPalette.brand(scheme) : MacPalette.tertiaryText(scheme))
                .frame(width: 7, height: 7)
                .frame(width: 11.5, height: 11.5)
        }
    }

    private var statusSubtitle: String {
        let count = appState.config.activeNodes.count
        if appState.config.isMeshOnlyMode {
            return "仅组网（直连上网）"
        }
        if appState.isActive {
            let title = appState.lifecycleState.displayTitle(isTCPFallback: appState.isTCPFallback)
            return "\(title) · \(String(count)) 个可用节点"
        }
        return count == 0 ? "导入节点或创建组网后即可连接" : "已就绪 · \(String(count)) 个可用节点"
    }

    private var powerButton: some View {
        let isActive = appState.isActive
        let canStart = appState.config.canStartCore
        let fill: Color = if isActive {
            scheme == .dark ? .white : MacPalette.connected(scheme)
        } else if canStart {
            MacPalette.prominentFill(scheme)
        } else {
            MacPalette.subtleFill(scheme)
        }
        let iconColor: Color = if isActive {
            scheme == .dark ? TsubasaXPalette.powerIconOnWhite() : .white
        } else {
            canStart ? .white : MacPalette.tertiaryText(scheme)
        }
        let glow: Color = if isActive {
            (scheme == .dark ? MacPalette.brand(scheme) : MacPalette.connected(scheme))
                .opacity(scheme == .dark ? 0.34 : 0.24)
        } else {
            canStart ? MacPalette.brand(scheme).opacity(0.24) : .clear
        }

        return Button {
            Task { await appState.toggleProxy() }
        } label: {
            ZStack {
                Circle()
                    .fill(fill)
                    .frame(width: 44, height: 44)
                    .shadow(color: glow, radius: 10, y: 2)
                if appState.isTransitioning {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: "power")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(iconColor)
                }
            }
            .contentShape(Circle())
        }
        .buttonStyle(TsubasaXPowerButtonStyle())
        .disabled(appState.isTransitioning || (!isActive && !canStart))
        .help(isActive ? "停止代理 (⌘K)" : "启动代理 (⌘K)")
        .accessibilityLabel(isActive ? "停止代理" : "启动代理")
    }
}
