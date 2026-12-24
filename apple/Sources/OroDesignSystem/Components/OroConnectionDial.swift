import OroShared
import SwiftUI

public struct OroConnectionDial: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isBreathing = false
    @State private var tapCounter = 0

    private let state: ConnectionLifecycleState
    private let isTCPFallback: Bool
    private let modeTitle: String
    private let connectedSince: Date?
    private let activeNodeCount: Int
    private let isTransitioning: Bool
    private let onToggle: @MainActor () -> Void

    public init(
        state: ConnectionLifecycleState,
        isTCPFallback: Bool,
        modeTitle: String,
        connectedSince: Date?,
        activeNodeCount: Int,
        isTransitioning: Bool,
        onToggle: @escaping @MainActor () -> Void
    ) {
        self.state = state
        self.isTCPFallback = isTCPFallback
        self.modeTitle = modeTitle
        self.connectedSince = connectedSince
        self.activeNodeCount = activeNodeCount
        self.isTransitioning = isTransitioning
        self.onToggle = onToggle
    }

    private var isActive: Bool {
        state == .connected || state == .degraded
    }

    private var effectiveTint: Color {
        switch state {
        case .disconnected:
            return OroPalette.brand(for: colorScheme)
        case .connected:
            return isTCPFallback
                ? OroPalette.warning(for: colorScheme)
                : OroPalette.connected(for: colorScheme)
        case .degraded:
            return OroPalette.warning(for: colorScheme)
        case .authorizing, .connecting, .disconnecting, .recovering:
            return OroPalette.transitioning(for: colorScheme)
        }
    }

    public var body: some View {
        VStack(spacing: OroSpacing.lg) {
            dialControl
            statusSummary
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, OroSpacing.lg)
        .onChange(of: isTransitioning, initial: true) { _, busy in
            updateBreathing(isBusy: busy, reduced: reduceMotion)
        }
        .onChange(of: reduceMotion) { _, reduced in
            updateBreathing(isBusy: isTransitioning, reduced: reduced)
        }
    }

    private func updateBreathing(isBusy: Bool, reduced: Bool) {
        if isBusy, !reduced {
            withAnimation(.easeInOut(duration: 1.0).repeatForever(autoreverses: true)) {
                isBreathing = true
            }
        } else {
            withAnimation(reduced ? nil : .easeOut(duration: 0.2)) {
                isBreathing = false
            }
        }
    }

    private var dialControl: some View {
        ZStack {
            Circle()
                .strokeBorder(
                    effectiveTint.opacity(outerRingOpacity),
                    lineWidth: contrast == .increased ? 2 : 1.25
                )
                .frame(width: 124, height: 124)
                .scaleEffect(isBreathing ? 1.05 : 1.0)

            Circle()
                .fill(effectiveTint.opacity(isActive ? (colorScheme == .dark ? 0.16 : 0.10) : 0.06))
                .frame(width: 106, height: 106)

            Button {
                tapCounter += 1
                onToggle()
            } label: {
                ZStack {
                    Circle()
                        .fill(effectiveTint)
                        .frame(width: 88, height: 88)

                    if isTransitioning {
                        ProgressView()
                            .tint(.white)
                            .controlSize(.regular)
                    } else {
                        Image(systemName: isActive ? "stop.fill" : "power")
                            .font(.system(size: 30, weight: .semibold))
                            .foregroundStyle(.white)
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(isTransitioning)
            .sensoryFeedback(.impact(weight: .medium), trigger: tapCounter)
            .accessibilityLabel(isActive ? "断开代理连接" : "开启代理连接")
            .accessibilityHint(isActive ? "点按以停止当前代理隧道" : "点按以建立代理连接")
        }
    }

    private var statusSummary: some View {
        VStack(spacing: OroSpacing.xs) {
            HStack(spacing: 6) {
                Image(systemName: state.symbolName(isTCPFallback: isTCPFallback))
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(isActive || isTransitioning ? effectiveTint : .secondary)
                    .accessibilityHidden(true)
                Text(state.displayTitle(isTCPFallback: isTCPFallback))
                    .font(.title2.weight(.semibold))
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
            }

            subtitleLine
                .font(.footnote)
                .foregroundStyle(.secondary)
                .monospacedDigit()
        }
        .accessibilityElement(children: .combine)
    }

    @ViewBuilder
    private var subtitleLine: some View {
        if isActive, let since = connectedSince {
            HStack(spacing: 4) {
                Text("\(modeTitle) · 已运行")
                Text(since, style: .timer)
            }
        } else if isTransitioning {
            Text(modeTitle)
        } else {
            Text("\(modeTitle) · \(activeNodeCount) 个可用节点")
        }
    }

    private var outerRingOpacity: Double {
        if isActive {
            return colorScheme == .dark ? 0.45 : 0.35
        }
        if isTransitioning {
            return isBreathing ? 0.55 : 0.22
        }
        return colorScheme == .dark ? 0.24 : 0.18
    }
}
