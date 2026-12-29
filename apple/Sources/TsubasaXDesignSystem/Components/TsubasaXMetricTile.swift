import SwiftUI

// Uniform equal-height KPI tile for 2x2 grids and telemetry summaries.
public struct TsubasaXMetricTile: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let title: String
    private let value: String
    private let symbol: String?
    private let tint: Color?
    private let valueTint: Color
    private let subtitle: String?
    private let progress: Double?
    private let progressTint: Color?

    public init(
        title: String,
        value: String,
        symbol: String? = nil,
        tint: Color? = nil,
        valueTint: Color = .primary,
        subtitle: String? = nil,
        progress: Double? = nil,
        progressTint: Color? = nil
    ) {
        self.title = title
        self.value = value
        self.symbol = symbol
        self.tint = tint
        self.valueTint = valueTint
        self.subtitle = subtitle
        self.progress = progress
        self.progressTint = progressTint
    }

    public var body: some View {
        let iconTint = tint ?? TsubasaXPalette.brand(for: colorScheme)
        let barTint = progressTint ?? iconTint

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 5) {
                if let symbol, !symbol.isEmpty {
                    Image(systemName: symbol)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(iconTint)
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Text(value)
                .font(.headline.monospacedDigit().weight(.bold))
                .foregroundStyle(valueTint)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.75)

            Spacer(minLength: 0)

            if let progress {
                progressBar(value: min(max(progress, 0), 1), tint: barTint)
            }

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            TsubasaXPalette.tileSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
                .strokeBorder(
                    (colorScheme == .dark ? Color.white : Color.black)
                        .opacity(contrast == .increased ? 0.22 : (colorScheme == .dark ? 0.08 : 0.05)),
                    lineWidth: contrast == .increased ? 1.0 : 0.6
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilitySummary)
    }

    private func progressBar(value: Double, tint: Color) -> some View {
        GeometryReader { proxy in
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08))
                Capsule()
                    .fill(tint)
                    .frame(width: max(4, proxy.size.width * value))
                    .animation(
                        reduceMotion ? .easeInOut(duration: 0.15) : .spring(duration: 0.35, bounce: 0),
                        value: value
                    )
            }
        }
        .frame(height: 5)
        .accessibilityHidden(true)
    }

    private var accessibilitySummary: String {
        if let subtitle, !subtitle.isEmpty {
            return "\(title)，\(value)，\(subtitle)"
        }
        return "\(title)，\(value)"
    }
}
