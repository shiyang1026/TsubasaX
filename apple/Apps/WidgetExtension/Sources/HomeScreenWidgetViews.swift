import AppIntents
import SwiftUI
import TsubasaXShared
import WidgetKit

struct SmallStatusWidgetView: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme

    let snapshot: WidgetSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                WidgetBrandMark(size: 36, cornerRadius: 10)
                Spacer(minLength: 4)
                WidgetPowerButton(snapshot: snapshot)
            }

            Spacer(minLength: 8)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                        .widgetAccentable(snapshot.isConnected || snapshot.isTransitioning)
                    Text(snapshot.statusLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(statusTextColor)
                        .lineLimit(1)
                }

                Text(snapshot.displayNodeName)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Spacer(minLength: 6)

            HStack(alignment: .center, spacing: 6) {
                Text(snapshot.latencyDisplayText)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(latencyColor)
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)

                Spacer(minLength: 4)

                Text(snapshot.shortModeLabel)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(modeCapsuleTextColor)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(modeCapsuleFill, in: Capsule())
                    .widgetAccentable(true)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)
    }

    private var statusDotColor: Color {
        if renderingMode != .fullColor {
            return snapshot.isConnected || snapshot.isTransitioning ? .primary : .secondary
        }
        return WidgetPalette.statusColor(for: snapshot.state, colorScheme: colorScheme)
    }

    private var statusTextColor: Color {
        if renderingMode != .fullColor {
            return snapshot.isConnected ? .primary : .secondary
        }
        return snapshot.isConnected
            ? WidgetPalette.statusColor(for: snapshot.state, colorScheme: colorScheme)
            : .secondary
    }

    private var latencyColor: Color {
        if renderingMode != .fullColor || !snapshot.hasMeasuredLatency {
            return .secondary
        }
        return WidgetPalette.latencyColor(for: snapshot.activeLatencyMs, colorScheme: colorScheme)
    }

    private var modeCapsuleTextColor: Color {
        if renderingMode != .fullColor {
            return .primary
        }
        return WidgetPalette.brand(for: colorScheme)
    }

    private var modeCapsuleFill: Color {
        if renderingMode != .fullColor {
            return Color.primary.opacity(0.12)
        }
        return WidgetPalette.modeSelectedFill(for: colorScheme)
    }
}

struct MediumStatusWidgetView: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme

    let snapshot: WidgetSnapshot

    private static let modes: [OutboundMode] = [.rule, .global, .direct]

    var body: some View {
        HStack(spacing: 12) {
            primaryControlColumn
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .leading)

            Rectangle()
                .fill(dividerColor)
                .frame(width: 1)
                .padding(.vertical, 2)

            modeSwitcherColumn
                .frame(width: 112)
                .frame(maxHeight: .infinity)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var primaryControlColumn: some View {
        VStack(alignment: .leading, spacing: 0) {
            HStack(alignment: .center, spacing: 8) {
                WidgetBrandMark(size: 32, cornerRadius: 9)

                VStack(alignment: .leading, spacing: 2) {
                    Text("TsubasaX")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(statusDotColor)
                            .frame(width: 6, height: 6)
                            .widgetAccentable(snapshot.isConnected || snapshot.isTransitioning)
                        Text(snapshot.statusLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(statusTextColor)
                            .lineLimit(1)
                    }
                }

                Spacer(minLength: 4)

                WidgetPowerButton(snapshot: snapshot)
            }

            Spacer(minLength: 8)

            VStack(alignment: .leading, spacing: 4) {
                Text(snapshot.displayNodeName)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.82)

                HStack(spacing: 5) {
                    Text(snapshot.latencyDisplayText)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(latencyColor)
                        .monospacedDigit()
                        .lineLimit(1)

                    if let meshSummary = snapshot.meshSummaryText {
                        Text("·")
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                        Text(meshSummary)
                            .font(.caption.weight(.medium))
                            .foregroundStyle(.secondary)
                            .monospacedDigit()
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                    }
                }
            }
        }
    }

    private var modeSwitcherColumn: some View {
        VStack(spacing: 6) {
            ForEach(Self.modes) { mode in
                modeButton(for: mode)
            }
        }
    }

    private func modeButton(for mode: OutboundMode) -> some View {
        let isSelected = snapshot.outboundMode == mode
        return Button(intent: SwitchOutboundModeIntent(mode: OutboundModeAppEnum(outboundMode: mode))) {
            HStack(spacing: 6) {
                Image(systemName: mode.widgetSymbolName)
                    .font(.system(size: 11, weight: isSelected ? .semibold : .medium))
                    .frame(width: 14, alignment: .center)
                Text(mode.widgetShortLabel)
                    .font(.caption.weight(isSelected ? .semibold : .medium))
                    .lineLimit(1)
                Spacer(minLength: 2)
                Circle()
                    .fill(indicatorColor(isSelected: isSelected))
                    .frame(width: 6, height: 6)
                    .opacity(isSelected ? 1 : 0)
            }
            .foregroundStyle(modeForeground(isSelected: isSelected))
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                modeBackground(isSelected: isSelected),
                in: RoundedRectangle(cornerRadius: 9, style: .continuous)
            )
            .widgetAccentable(isSelected)
        }
        .buttonStyle(.plain)
        .accessibilityLabel("切换到\(mode.widgetShortLabel)模式")
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var statusDotColor: Color {
        if renderingMode != .fullColor {
            return snapshot.isConnected || snapshot.isTransitioning ? .primary : .secondary
        }
        return WidgetPalette.statusColor(for: snapshot.state, colorScheme: colorScheme)
    }

    private var statusTextColor: Color {
        if renderingMode != .fullColor {
            return snapshot.isConnected ? .primary : .secondary
        }
        return snapshot.isConnected
            ? WidgetPalette.statusColor(for: snapshot.state, colorScheme: colorScheme)
            : .secondary
    }

    private var latencyColor: Color {
        if renderingMode != .fullColor || !snapshot.hasMeasuredLatency {
            return .secondary
        }
        return WidgetPalette.latencyColor(for: snapshot.activeLatencyMs, colorScheme: colorScheme)
    }

    private var dividerColor: Color {
        if renderingMode != .fullColor {
            return Color.primary.opacity(0.16)
        }
        return WidgetPalette.hairline(for: colorScheme)
    }

    private func modeForeground(isSelected: Bool) -> Color {
        if renderingMode != .fullColor {
            return isSelected ? .primary : .secondary
        }
        if isSelected {
            return WidgetPalette.brand(for: colorScheme)
        }
        return .secondary
    }

    private func modeBackground(isSelected: Bool) -> Color {
        if renderingMode != .fullColor {
            return isSelected ? Color.primary.opacity(0.18) : Color.primary.opacity(0.06)
        }
        return isSelected
            ? WidgetPalette.modeSelectedFill(for: colorScheme)
            : WidgetPalette.mutedSurface(for: colorScheme)
    }

    private func indicatorColor(isSelected: Bool) -> Color {
        guard isSelected else { return .clear }
        if renderingMode != .fullColor {
            return .primary
        }
        return WidgetPalette.brand(for: colorScheme)
    }
}
