import SwiftUI
import TsubasaXShared

// Hero tunnel control bar: fixed-baseline status text on the left, continuous-form power button
// with transient outer arc ring and tactile press feedback on the right.
public struct TsubasaXTunnelStatusBar: View {
    enum HeadlinePhase: Hashable {
        case unconfigured
        case ready
        case transitioning(ConnectionLifecycleState)
        case activeTimer
        case activeLabel
    }

    enum VisualPhase: Equatable {
        case unconfigured
        case ready
        case connecting
        case disconnecting
        case connected
        case degraded
    }

    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @ScaledMetric(relativeTo: .title3) private var headlineSize: CGFloat = 24
    @ScaledMetric(relativeTo: .title3) private var headlineMinHeight: CGFloat = 29
    @ScaledMetric(relativeTo: .caption) private var subtitleMinHeight: CGFloat = 18
    @State private var tapCounter = 0

    let state: ConnectionLifecycleState
    let isTCPFallback: Bool
    let connectedSince: Date?
    let activeNodeCount: Int
    let isTransitioning: Bool
    let channelIndicator: TsubasaXChannelIndicator?
    let enableIPv6: Bool
    let hasElevatedLoss: Bool
    let isMeshOnlyMode: Bool
    let onToggle: @MainActor () -> Void

    public init(
        state: ConnectionLifecycleState,
        isTCPFallback: Bool,
        connectedSince: Date?,
        activeNodeCount: Int,
        isTransitioning: Bool,
        channelIndicator: TsubasaXChannelIndicator? = nil,
        enableIPv6: Bool = false,
        hasElevatedLoss: Bool = false,
        isMeshOnlyMode: Bool = false,
        onToggle: @escaping @MainActor () -> Void
    ) {
        self.state = state
        self.isTCPFallback = isTCPFallback
        self.connectedSince = connectedSince
        self.activeNodeCount = activeNodeCount
        self.isTransitioning = isTransitioning
        self.channelIndicator = channelIndicator
        self.enableIPv6 = enableIPv6
        self.hasElevatedLoss = hasElevatedLoss
        self.isMeshOnlyMode = isMeshOnlyMode
        self.onToggle = onToggle
    }

    public var body: some View {
        TsubasaXSurfaceCard(padding: 15, elevated: true) {
            HStack(spacing: TsubasaXSpacing.md) {
                VStack(alignment: .leading, spacing: 3) {
                    ZStack(alignment: .leading) {
                        primaryHeadline
                            .id(headlinePhase)
                            .transition(textTransition)
                    }
                    .frame(minHeight: headlineMinHeight, alignment: .leading)

                    subtitleRow
                        .frame(minHeight: subtitleMinHeight, alignment: .leading)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .animation(
                    reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.28, bounce: 0),
                    value: headlinePhase
                )
                .accessibilityElement(children: .combine)

                powerButton
            }
        }
    }

    private var primaryHeadline: some View {
        Group {
            switch headlinePhase {
            case .activeTimer:
                if let since = connectedSince {
                    Text(since, style: .timer)
                        .contentTransition(.numericText(countsDown: false))
                } else {
                    Text(state.displayTitle(isTCPFallback: isTCPFallback))
                }
            case .activeLabel:
                Text(state.displayTitle(isTCPFallback: isTCPFallback))
            case let .transitioning(transitionState):
                Text(transitionState.displayTitle(isTCPFallback: isTCPFallback))
            case .unconfigured:
                Text("未配置")
            case .ready:
                Text("就绪")
            }
        }
        .font(.system(size: headlineSize, weight: .semibold).monospacedDigit())
        .foregroundStyle(.primary)
        .lineLimit(1)
        .minimumScaleFactor(0.75)
    }

    @ViewBuilder
    private var subtitleRow: some View {
        let warn = TsubasaXPalette.warning(for: colorScheme)
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: 4) {
                Text(subtitleText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isDegradedVisual ? warn : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                if isActive {
                    activeBadges(warn: warn)
                }
            }
        } else {
            HStack(spacing: 6) {
                Text(subtitleText)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(isDegradedVisual ? warn : .secondary)
                    .lineLimit(1)
                if isActive {
                    activeBadges(warn: warn)
                }
            }
        }
    }

    private func activeBadges(warn: Color) -> some View {
        HStack(spacing: 6) {
            if hasElevatedLoss {
                TsubasaXCapabilityBadge("丢包偏高", tint: warn)
            } else if let channelIndicator {
                TsubasaXCapabilityBadge(
                    channelIndicator.title,
                    tint: channelIndicator.tint(for: colorScheme)
                )
            }
            if enableIPv6, !hasElevatedLoss {
                TsubasaXCapabilityBadge("IPv6")
            }
        }
    }

    private var powerButton: some View {
        let canStart = activeNodeCount > 0 || isMeshOnlyMode
        let isDisabled = isTransitioning || (!isActive && !canStart)
        let glow = buttonGlowColor
        let ringColor: Color = visualPhase == .disconnecting
            ? .secondary
            : TsubasaXPalette.brand(for: colorScheme)

        return Button {
            tapCounter += 1
            onToggle()
        } label: {
            ZStack {
                if isTransitioning {
                    TransitionArcRing(
                        color: ringColor,
                        colorScheme: colorScheme,
                        reduceMotion: reduceMotion
                    )
                    .transition(.opacity)
                }

                Circle()
                    .fill(buttonFillColor)
                    .frame(width: 46, height: 46)
                    .shadow(color: glow, radius: glow == .clear ? 0 : 11, y: 2)

                Image(systemName: "power")
                    .font(.system(size: 19, weight: .bold))
                    .foregroundStyle(buttonIconColor)
                    .opacity(isTransitioning ? 0.80 : 1.0)
            }
            .frame(width: 54, height: 54)
            .contentShape(Circle())
            .animation(
                reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.34, bounce: 0.10),
                value: visualPhase
            )
        }
        .buttonStyle(TsubasaXPowerButtonStyle())
        .disabled(isDisabled)
        .sensoryFeedback(.impact(flexibility: .solid, intensity: 0.55), trigger: tapCounter)
        .accessibilityLabel(isActive ? "停止代理" : "启动代理")
    }
}

extension TsubasaXTunnelStatusBar {
    var isActive: Bool {
        state == .connected || state == .degraded
    }

    var isDegradedVisual: Bool {
        state == .degraded || (state == .connected && isTCPFallback)
    }

    var headlinePhase: HeadlinePhase {
        if isActive {
            return connectedSince != nil ? .activeTimer : .activeLabel
        }
        if isTransitioning {
            return .transitioning(state)
        }
        return (activeNodeCount == 0 && !isMeshOnlyMode) ? .unconfigured : .ready
    }

    var visualPhase: VisualPhase {
        if isActive {
            return isDegradedVisual ? .degraded : .connected
        }
        if isTransitioning {
            return state == .disconnecting ? .disconnecting : .connecting
        }
        return (activeNodeCount == 0 && !isMeshOnlyMode) ? .unconfigured : .ready
    }

    var textTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .opacity.combined(with: .offset(y: 4)),
            removal: .opacity.combined(with: .offset(y: -4))
        )
    }

    var subtitleText: String {
        if isActive {
            if isMeshOnlyMode {
                return "仅组网（直连上网）"
            }
            return state.displayTitle(isTCPFallback: isTCPFallback)
        }
        switch state {
        case .authorizing:
            return "等待系统授权…"
        case .connecting:
            return "正在建立隧道…"
        case .disconnecting:
            return "正在断开隧道…"
        case .recovering:
            return "正在恢复连接…"
        case .disconnected, .connected, .degraded:
            if isMeshOnlyMode {
                return "仅组网（直连上网）"
            }
            return activeNodeCount == 0 ? "导入节点后即可连接" : "\(activeNodeCount) 个可用节点"
        }
    }

    var buttonFillColor: Color {
        let accent = TsubasaXPalette.brand(for: colorScheme)
        switch visualPhase {
        case .unconfigured:
            return TsubasaXPalette.tileSurface(for: colorScheme)
        case .ready:
            return TsubasaXPalette.prominentBrandFill(for: colorScheme)
        case .connecting:
            return accent.opacity(colorScheme == .dark ? 0.22 : 0.14)
        case .disconnecting:
            return colorScheme == .dark ? Color.white.opacity(0.12) : Color.black.opacity(0.08)
        case .connected:
            return colorScheme == .dark ? .white : TsubasaXPalette.connected(for: colorScheme)
        case .degraded:
            return colorScheme == .dark ? .white : TsubasaXPalette.warning(for: colorScheme)
        }
    }

    var buttonIconColor: Color {
        let accent = TsubasaXPalette.brand(for: colorScheme)
        switch visualPhase {
        case .unconfigured, .disconnecting:
            return .secondary
        case .ready:
            return .white
        case .connecting:
            return accent.opacity(0.88)
        case .connected:
            return colorScheme == .dark ? TsubasaXPalette.powerIconOnWhite() : .white
        case .degraded:
            // Use deep amber on white fill in dark mode to maintain >= 5:1 contrast.
            return colorScheme == .dark ? TsubasaXPalette.warning(for: .light) : .white
        }
    }

    var buttonGlowColor: Color {
        let accent = TsubasaXPalette.brand(for: colorScheme)
        switch visualPhase {
        case .ready:
            return accent.opacity(colorScheme == .dark ? 0.34 : 0.24)
        case .connecting:
            return accent.opacity(colorScheme == .dark ? 0.22 : 0.14)
        case .connected:
            let base = colorScheme == .dark ? accent : TsubasaXPalette.connected(for: colorScheme)
            return base.opacity(colorScheme == .dark ? 0.34 : 0.28)
        case .degraded:
            return TsubasaXPalette.warning(for: colorScheme).opacity(colorScheme == .dark ? 0.34 : 0.26)
        case .unconfigured, .disconnecting:
            return .clear
        }
    }
}

// Isolated leaf subview mounted strictly while transitioning so Core Animation rotation
// stops and releases completely during idle and connected states.
private struct TransitionArcRing: View {
    let color: Color
    let colorScheme: ColorScheme
    let reduceMotion: Bool
    @State private var spinning = false

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(
                    color.opacity(colorScheme == .dark ? 0.20 : 0.16),
                    lineWidth: 2.2
                )
                .frame(width: 54, height: 54)

            if !reduceMotion {
                Circle()
                    .trim(from: 0.0, to: 0.32)
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [color.opacity(0.08), color]),
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(115)
                        ),
                        style: StrokeStyle(lineWidth: 2.5, lineCap: .round)
                    )
                    .frame(width: 51.5, height: 51.5)
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .onAppear {
                        withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                            spinning = true
                        }
                    }
                    .onDisappear {
                        spinning = false
                    }
            }
        }
        .accessibilityHidden(true)
    }
}
