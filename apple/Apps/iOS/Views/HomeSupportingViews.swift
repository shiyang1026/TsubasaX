import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

private struct HeroPowerPalette {
    let fill: Color
    let icon: Color
    let glow: Color
}

// Unified Hero connection control card: isolates telemetry pills into leaf subviews
// so 1.5s traffic ticks never invalidate the hero card or top-level HomeView.
struct HomeHeroControlCard: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @ScaledMetric(relativeTo: .title2) private var headlineSize: CGFloat = 28
    @State private var toggleTapCounter = 0

    let onOpenOutboundPicker: @MainActor () -> Void

    private var isActive: Bool { appState.isTunnelActive }
    private var isTransitioning: Bool { appState.isTransitioning }

    private var isDegradedVisual: Bool {
        appState.lifecycleState == .degraded
            || (appState.lifecycleState == .connected && appState.effectiveIsTCPFallbackActive)
    }

    private var canPickOutbound: Bool {
        appState.config.hasActiveNodes || !appState.config.activeMeshExits.isEmpty
    }

    private var statusTint: Color {
        if appState.lifecycleState == .connected, appState.effectiveIsTCPFallbackActive {
            return TsubasaXPalette.warning(for: colorScheme)
        }
        return TsubasaXPalette.statusColor(for: appState.lifecycleState, colorScheme: colorScheme)
    }

    private var accentGradientTint: Color {
        guard isActive else { return TsubasaXPalette.brand(for: colorScheme) }
        return isDegradedVisual
            ? TsubasaXPalette.warning(for: colorScheme)
            : TsubasaXPalette.connected(for: colorScheme)
    }

    var body: some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg, elevated: true) {
            VStack(alignment: .leading, spacing: 14) {
                heroHeaderRow
                Divider().opacity(colorScheme == .dark ? 0.5 : 0.7)
                HomeHeroOutboundRow(canPickOutbound: canPickOutbound, onOpenOutboundPicker: onOpenOutboundPicker)
                if canPickOutbound, !appState.config.isMeshOnlyMode {
                    HomeOutboundModeSegmentedBar(selectedMode: appState.config.settings.outboundMode) { mode in
                        Task { await appState.setOutboundMode(mode) }
                    }
                }
            }
        }
        .background(
            LinearGradient(
                colors: [accentGradientTint.opacity(colorScheme == .dark ? 0.16 : 0.07), .clear],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.card, style: .continuous)
        )
    }

    private var heroHeaderRow: some View {
        HStack(alignment: .center, spacing: TsubasaXSpacing.md) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    TsubasaXStatusPill(
                        appState.lifecycleState.displayTitle(isTCPFallback: appState.effectiveIsTCPFallbackActive),
                        symbol: appState.lifecycleState
                            .symbolName(isTCPFallback: appState.effectiveIsTCPFallbackActive),
                        tint: statusTint
                    )
                    HomeHeroStatusBadges()
                }

                heroHeadline
                    .animation(
                        reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.28, bounce: 0),
                        value: headlinePhase
                    )

                Text(subtitleText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isDegradedVisual ? TsubasaXPalette.warning(for: colorScheme) : .secondary)
                    .lineLimit(1)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            powerButton
        }
    }

    private var heroHeadline: some View {
        Group {
            if isActive, let since = appState.connectedSince {
                Text(since, style: .timer)
                    .contentTransition(.numericText(countsDown: false))
            } else if isActive {
                Text("已保护")
            } else if isTransitioning {
                Text(appState.lifecycleState.displayTitle(isTCPFallback: appState.effectiveIsTCPFallbackActive))
            } else if appState.config.activeNodes.isEmpty, !appState.config.isMeshOnlyMode {
                Text("未配置")
            } else {
                Text("准备就绪")
            }
        }
        .font(.system(size: headlineSize, weight: .bold).monospacedDigit())
        .foregroundStyle(.primary)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
        .id(headlinePhase)
        .transition(reduceMotion ? .opacity : .opacity.combined(with: .offset(y: 3)))
    }

    private var powerButton: some View {
        let canStart = !appState.config.activeNodes.isEmpty || appState.config.isMeshOnlyMode
        let palette = powerButtonPalette(canStart: canStart)
        let ringColor: Color = appState.lifecycleState == .disconnecting
            ? .secondary
            : TsubasaXPalette.brand(for: colorScheme)

        return Button {
            toggleTapCounter += 1
            Task { await appState.toggleConnection() }
        } label: {
            ZStack {
                if isTransitioning {
                    HomeHeroTransitionArcRing(color: ringColor, colorScheme: colorScheme, reduceMotion: reduceMotion)
                        .transition(.opacity)
                }
                Circle()
                    .fill(palette.fill)
                    .frame(width: 54, height: 54)
                    .shadow(color: palette.glow, radius: palette.glow == .clear ? 0 : 12, y: 3)
                Image(systemName: "power")
                    .font(.system(size: 22, weight: .bold))
                    .foregroundStyle(palette.icon)
                    .opacity(isTransitioning ? 0.8 : 1.0)
            }
            .frame(width: 64, height: 64)
            .contentShape(Circle())
            .animation(
                reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.34, bounce: 0.10),
                value: appState.lifecycleState
            )
        }
        .buttonStyle(TsubasaXPowerButtonStyle())
        .disabled(isTransitioning || (!isActive && !canStart))
        .sensoryFeedback(.impact(flexibility: .solid, intensity: 0.55), trigger: toggleTapCounter)
        .accessibilityLabel(isActive ? "停止代理" : "启动代理")
    }

    private var headlinePhase: String {
        if isActive { return appState.connectedSince != nil ? "timer" : "active" }
        if isTransitioning { return appState.lifecycleState.rawValue }
        return (appState.config.activeNodes.isEmpty && !appState.config.isMeshOnlyMode) ? "empty" : "ready"
    }

    private var subtitleText: String {
        if isActive {
            return appState.config.isMeshOnlyMode
                ? "仅组网（直连上网）"
                : appState.config.settings.outboundMode.displayTitle
        }
        switch appState.lifecycleState {
        case .authorizing: return "等待系统授权…"
        case .connecting: return "正在建立加密隧道…"
        case .disconnecting: return "正在断开连接…"
        case .recovering: return "正在恢复连接…"
        case .disconnected, .connected, .degraded:
            if appState.config.isMeshOnlyMode { return "仅组网（直连上网）" }
            let count = appState.config.activeNodes.count
            return count == 0 ? "导入节点后即可一键连接" : "\(count) 个可用节点"
        }
    }

    private func powerButtonPalette(canStart: Bool) -> HeroPowerPalette {
        let brand = TsubasaXPalette.brand(for: colorScheme)
        let isDark = colorScheme == .dark
        if isActive {
            if isDegradedVisual {
                let warn = TsubasaXPalette.warning(for: colorScheme)
                return HeroPowerPalette(
                    fill: isDark ? .white : warn,
                    icon: isDark ? TsubasaXPalette.warning(for: .light) : .white,
                    glow: warn.opacity(isDark ? 0.34 : 0.28)
                )
            }
            let green = TsubasaXPalette.connected(for: colorScheme)
            return HeroPowerPalette(
                fill: isDark ? .white : green,
                icon: isDark ? TsubasaXPalette.powerIconOnWhite() : .white,
                glow: (isDark ? brand : green).opacity(isDark ? 0.34 : 0.28)
            )
        }
        if isTransitioning {
            let isDisconnecting = appState.lifecycleState == .disconnecting
            return HeroPowerPalette(
                fill: isDisconnecting
                    ? (isDark ? Color.white.opacity(0.12) : Color.black.opacity(0.08))
                    : brand.opacity(isDark ? 0.22 : 0.14),
                icon: isDisconnecting ? .secondary : brand,
                glow: isDisconnecting ? .clear : brand.opacity(isDark ? 0.22 : 0.14)
            )
        }
        if canStart {
            return HeroPowerPalette(
                fill: TsubasaXPalette.prominentBrandFill(for: colorScheme),
                icon: .white,
                glow: brand.opacity(isDark ? 0.32 : 0.22)
            )
        }
        return HeroPowerPalette(fill: TsubasaXPalette.tileSurface(for: colorScheme), icon: .secondary, glow: .clear)
    }
}

private struct HomeHeroStatusBadges: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let isDirectPath = appState.isDirectPath
        let elevatedLoss = appState.isTunnelActive && !isDirectPath && appState.telemetry.hasElevatedLoss
        let channel = (appState.isTunnelActive && !isDirectPath) ? appState.telemetry.channelIndicator : nil

        if elevatedLoss {
            TsubasaXCapabilityBadge("丢包偏高", tint: TsubasaXPalette.warning(for: colorScheme))
        } else if let channel {
            TsubasaXCapabilityBadge(channel.title, tint: channel.tint(for: colorScheme))
        } else if appState.isTunnelActive, appState.config.settings.dns.enableIPv6 {
            TsubasaXCapabilityBadge("IPv6")
        }
    }
}

private struct HomeHeroOutboundRow: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let canPickOutbound: Bool
    let onOpenOutboundPicker: @MainActor () -> Void

    var body: some View {
        let isMeshOnly = appState.config.isMeshOnlyMode
        let isDirect = appState.isDirectPath
        let title: String = if isMeshOnly {
            "仅组网（直连上网）"
        } else if !canPickOutbound {
            "未配置出口"
        } else if isDirect {
            "全局直连"
        } else {
            OutboundDisplayName.displayName(for: appState.currentSelectedDefaultOutbound)
        }
        let rtt: Int? = (appState.isTunnelActive && !isDirect && !isMeshOnly)
            ? appState.telemetry.displayedRTTMS
            : nil
        let badgeSymbol = isDirect ? "arrow.forward" : "point.3.connected.trianglepath.dotted"
        let badgeTint = isDirect
            ? TsubasaXPalette.connected(for: colorScheme)
            : TsubasaXPalette.brand(for: colorScheme)

        Button(action: onOpenOutboundPicker) {
            HStack(spacing: 12) {
                TsubasaXIconBadge(badgeSymbol, tint: badgeTint, size: 34, style: .soft)
                VStack(alignment: .leading, spacing: 2) {
                    Text("当前出站策略")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                }
                Spacer(minLength: TsubasaXSpacing.sm)
                if let rtt, rtt > 0 {
                    let tier = LatencyTier.classify(rtt)
                    TsubasaXStatusPill(
                        "\(rtt) ms",
                        symbol: tier.symbolName,
                        tint: TsubasaXPalette.latencyColor(for: tier, colorScheme: colorScheme)
                    )
                }
                if canPickOutbound {
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .disabled(!canPickOutbound)
        .accessibilityLabel(rtt.map { "当前出站策略：\(title)，延迟 \($0) 毫秒" } ?? "当前出站策略：\(title)")
        .accessibilityHint(canPickOutbound ? "轻点切换默认出口" : "")
    }
}

private struct HomeOutboundModeSegmentedBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Namespace private var modeHighlightNamespace
    @State private var selectionCounter = 0

    let selectedMode: OutboundMode
    let onSelect: @MainActor (OutboundMode) -> Void

    var body: some View {
        let brand = TsubasaXPalette.brand(for: colorScheme)

        TsubasaXGlassContainer(spacing: 4) {
            HStack(spacing: 4) {
                ForEach(OutboundMode.allCases) { mode in
                    let isSelected = mode == selectedMode
                    Button {
                        guard mode != selectedMode else { return }
                        selectionCounter += 1
                        onSelect(mode)
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: symbol(for: mode))
                                .font(.caption.weight(.semibold))
                                .accessibilityHidden(true)
                            Text(mode.shortTitle)
                                .font(.subheadline.weight(isSelected ? .semibold : .medium))
                                .lineLimit(1)
                        }
                        .foregroundStyle(isSelected ? brand : .secondary)
                        .frame(maxWidth: .infinity, minHeight: 38)
                        .background {
                            if isSelected { selectedPillBackground(brand: brand) }
                        }
                        .contentShape(RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("出站模式：\(mode.displayTitle)")
                    .accessibilityAddTraits(isSelected ? .isSelected : [])
                }
            }
            .padding(4)
            .tsubasaxGlassSurface(shape: .roundedRect(TsubasaXRadius.tile), interactive: false)
        }
        .animation(
            reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.28, bounce: 0.08),
            value: selectedMode
        )
        .sensoryFeedback(.selection, trigger: selectionCounter)
    }

    @ViewBuilder
    private func selectedPillBackground(brand: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
        let base = shape
            .fill(brand.opacity(colorScheme == .dark ? 0.22 : 0.12))
            .overlay(shape.strokeBorder(brand.opacity(colorScheme == .dark ? 0.42 : 0.26), lineWidth: 0.8))
        if reduceMotion { base } else { base.matchedGeometryEffect(id: "home-mode-pill", in: modeHighlightNamespace) }
    }

    private func symbol(for mode: OutboundMode) -> String {
        switch mode {
        case .rule: return "arrow.triangle.branch"
        case .global: return "globe"
        case .direct: return "arrow.forward"
        }
    }
}

struct QuickOutboundPickerSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    @State private var selectionCounter = 0

    private let columns = [GridItem(.flexible(), spacing: 12), GridItem(.flexible(), spacing: 12)]

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    TsubasaXSectionHeader(
                        "可用出口",
                        count: defaultGroupMembers.count,
                        actionSymbol: "speedometer",
                        actionAccessibilityLabel: "测试默认出口延迟",
                        isDisabled: !appState.isTunnelActive
                    ) {
                        Task { await appState.testGroupDelay(groupTag: TsubasaXConstants.groupDefault) }
                    }

                    LazyVGrid(columns: columns, spacing: 12) {
                        ForEach(defaultGroupMembers, id: \.self) { member in
                            Button {
                                selectionCounter += 1
                                Task {
                                    await appState.selectOutbound(
                                        group: TsubasaXConstants.groupDefault,
                                        outbound: member
                                    )
                                    dismiss()
                                }
                            } label: {
                                let logical = OutboundDisplayName.logicalTag(for: member)
                                let delayMS = appState.telemetry.nodeDelays[member]
                                    ?? appState.telemetry.nodeDelays[logical]
                                PolicyMemberTileCard(
                                    name: OutboundDisplayName.displayName(for: member),
                                    badgeText: tileBadge(for: member),
                                    delayMS: delayMS,
                                    isTesting: appState.telemetry.testingNodeTags.contains(member),
                                    isSelected: member == appState.selectedDefaultMember,
                                    isDisabled: !appState.isTunnelActive
                                )
                            }
                            .buttonStyle(TsubasaXCardPressButtonStyle())
                        }
                    }
                }
                .padding(.horizontal, TsubasaXSpacing.lg)
                .padding(.top, TsubasaXSpacing.md)
                .padding(.bottom, 32)
            }
            .background(TsubasaXPalette.canvasBackground(for: colorScheme))
            .navigationTitle("默认出口")
            .navigationBarTitleDisplayMode(.inline)
            .sensoryFeedback(.selection, trigger: selectionCounter)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("完成") { dismiss() } }
            }
        }
    }

    private func tileBadge(for member: String) -> String {
        let logicalMember = OutboundDisplayName.logicalTag(for: member)
        let resolvedLogical = OutboundDisplayName.logicalTag(for: appState.telemetry.resolvedDefaultNode)
        if appState.isTunnelActive,
           member == appState.selectedDefaultMember,
           !resolvedLogical.isEmpty,
           resolvedLogical != logicalMember
        {
            return OutboundDisplayName.displayName(for: resolvedLogical)
        }
        if member == TsubasaXConstants.groupAuto { return "自动优选" }
        if member == TsubasaXConstants.groupFallback { return "故障转移" }
        if member == TsubasaXConstants.outboundDirect { return "直连" }
        if let node = appState.config.nodes.first(where: { $0.name == logicalMember }) {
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
