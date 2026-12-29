import SwiftUI

public struct TsubasaXGuideStep: Identifiable, Sendable, Equatable {
    public let id: Int
    public let title: String
    public let detail: String
    public let symbol: String?

    public init(number: Int, title: String, detail: String, symbol: String? = nil) {
        id = number
        self.title = title
        self.detail = detail
        self.symbol = symbol
    }
}

public struct TsubasaXStepGuideCard: View {
    @Environment(\.colorScheme) private var colorScheme

    private let title: String?
    private let accent: Color?
    private let steps: [TsubasaXGuideStep]

    public init(
        title: String? = nil,
        accent: Color? = nil,
        steps: [TsubasaXGuideStep]
    ) {
        self.title = title
        self.accent = accent
        self.steps = steps
    }

    public var body: some View {
        let resolvedAccent = accent ?? TsubasaXPalette.brand(for: colorScheme)

        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                }

                VStack(alignment: .leading, spacing: 0) {
                    ForEach(Array(steps.enumerated()), id: \.element.id) { index, step in
                        stepRow(
                            step: step,
                            accent: resolvedAccent,
                            isLast: index == steps.count - 1
                        )
                    }
                }
            }
        }
    }

    private func stepRow(step: TsubasaXGuideStep, accent: Color, isLast: Bool) -> some View {
        HStack(alignment: .top, spacing: TsubasaXSpacing.md) {
            VStack(spacing: 0) {
                ZStack {
                    Circle()
                        .fill(accent.opacity(colorScheme == .dark ? 0.22 : 0.12))
                        .frame(width: 28, height: 28)
                    Circle()
                        .strokeBorder(accent.opacity(0.28), lineWidth: 0.75)
                        .frame(width: 28, height: 28)
                    Text("\(step.id)")
                        .font(.footnote.weight(.bold).monospacedDigit())
                        .foregroundStyle(accent)
                }

                if !isLast {
                    Rectangle()
                        .fill(accent.opacity(colorScheme == .dark ? 0.22 : 0.16))
                        .frame(width: 1.5)
                        .frame(minHeight: 16, maxHeight: .infinity)
                        .padding(.vertical, 3)
                }
            }
            .frame(width: 28)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    if let symbol = step.symbol, !symbol.isEmpty {
                        Image(systemName: symbol)
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(accent)
                            .accessibilityHidden(true)
                    }
                    Text(step.title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                }
                Text(step.detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            .padding(.bottom, isLast ? 0 : TsubasaXSpacing.md)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("第 \(step.id) 步，\(step.title)，\(step.detail)")
    }
}
