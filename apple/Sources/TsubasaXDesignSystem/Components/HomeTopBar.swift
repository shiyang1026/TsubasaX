import SwiftUI
import TsubasaXShared

public extension TsubasaXChannelIndicator {
    func tint(for colorScheme: ColorScheme) -> Color {
        switch self {
        case .quiesced, .idle:
            .secondary
        case .faketcp:
            TsubasaXPalette.transitioning(for: colorScheme)
        case .udp:
            TsubasaXPalette.connected(for: colorScheme)
        case .tcpFallback:
            TsubasaXPalette.warning(for: colorScheme)
        }
    }
}

// Direction B 44pt top status & outbound mode bar: displays target/active outbound on the left
// and compact outbound mode pill on the right without wasting vertical title space.
public struct TsubasaXHomeTopBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var modeSelectionCounter = 0

    private let state: ConnectionLifecycleState
    private let isTCPFallback: Bool
    private let outboundTitle: String
    private let rttMS: Int?
    private let outboundMode: OutboundMode
    private let canPickOutbound: Bool
    private let showModeControl: Bool
    private let onOpenOutboundPicker: @MainActor () -> Void
    private let onSelectMode: @MainActor (OutboundMode) -> Void

    public init(
        state: ConnectionLifecycleState,
        isTCPFallback: Bool,
        outboundTitle: String,
        rttMS: Int?,
        outboundMode: OutboundMode,
        canPickOutbound: Bool,
        showModeControl: Bool,
        onOpenOutboundPicker: @escaping @MainActor () -> Void,
        onSelectMode: @escaping @MainActor (OutboundMode) -> Void
    ) {
        self.state = state
        self.isTCPFallback = isTCPFallback
        self.outboundTitle = outboundTitle
        self.rttMS = rttMS
        self.outboundMode = outboundMode
        self.canPickOutbound = canPickOutbound
        self.showModeControl = showModeControl
        self.onOpenOutboundPicker = onOpenOutboundPicker
        self.onSelectMode = onSelectMode
    }

    private var isActive: Bool {
        state == .connected || state == .degraded
    }

    private var isTransitioning: Bool {
        state == .authorizing || state == .connecting || state == .disconnecting || state == .recovering
    }

    private var dotColor: Color {
        if state == .connected, isTCPFallback {
            return TsubasaXPalette.warning(for: colorScheme)
        }
        if state == .disconnected {
            return Color.secondary.opacity(0.55)
        }
        return TsubasaXPalette.statusColor(for: state, colorScheme: colorScheme)
    }

    private var outboundAccessibilityLabel: String {
        if isActive, let rttMS, rttMS > 0 {
            return "默认出口：\(outboundTitle)，延迟 \(rttMS) 毫秒"
        }
        return "默认出口：\(outboundTitle)"
    }

    public var body: some View {
        Group {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
                    outboundButton
                    if showModeControl {
                        modePickerPill
                    }
                }
            } else {
                HStack(spacing: TsubasaXSpacing.sm) {
                    outboundButton
                    Spacer(minLength: TsubasaXSpacing.sm)
                    if showModeControl {
                        modePickerPill
                    }
                }
            }
        }
        .animation(
            reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.30, bounce: 0.08),
            value: state
        )
    }

    private var outboundButton: some View {
        Button(action: onOpenOutboundPicker) {
            HStack(spacing: 7) {
                statusDot
                Text(outboundTitle)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                if isActive, let rttMS, rttMS > 0 {
                    let tier = LatencyTier.classify(rttMS)
                    Text("\(rttMS) ms")
                        .font(.caption.monospacedDigit().weight(.semibold))
                        .foregroundStyle(TsubasaXPalette.latencyColor(for: tier, colorScheme: colorScheme))
                        .contentTransition(.numericText())
                        .fixedSize(horizontal: true, vertical: false)
                }

                if canPickOutbound {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .disabled(!canPickOutbound)
        .accessibilityLabel(outboundAccessibilityLabel)
        .accessibilityHint(canPickOutbound ? "轻点切换默认出口" : "")
    }

    private var statusDot: some View {
        let showHalo = isActive || isTransitioning
        return ZStack {
            Circle()
                .fill(dotColor.opacity(showHalo ? 0.24 : 0))
                .frame(width: 16, height: 16)
                .scaleEffect(showHalo ? 1.0 : 0.65)
            Circle()
                .fill(dotColor)
                .frame(width: 7, height: 7)
        }
        .frame(width: 16, height: 16)
        .accessibilityHidden(true)
    }

    private var modePickerPill: some View {
        let pillTitle = dynamicTypeSize.isAccessibilitySize ? outboundMode.shortTitle : outboundMode.displayTitle
        return Menu {
            ForEach(OutboundMode.allCases) { mode in
                Button {
                    if mode != outboundMode {
                        modeSelectionCounter += 1
                    }
                    onSelectMode(mode)
                } label: {
                    if mode == outboundMode {
                        Label(mode.displayTitle, systemImage: "checkmark")
                    } else {
                        Text(mode.displayTitle)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(pillTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 6)
            .background(
                colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.055),
                in: Capsule()
            )
            .overlay(
                Capsule().strokeBorder(
                    colorScheme == .dark ? Color.white.opacity(0.10) : Color.black.opacity(0.04),
                    lineWidth: 0.5
                )
            )
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .menuIndicator(.hidden)
        .buttonStyle(.plain)
        .sensoryFeedback(.selection, trigger: modeSelectionCounter)
        .accessibilityLabel("出站模式：\(outboundMode.displayTitle)")
    }
}
