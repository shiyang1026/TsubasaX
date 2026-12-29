import SwiftUI

// Egern / Surge style Policy Group Card and 2-column Node Grid Tile.
public struct TsubasaXPolicyGroupCard: View {
    @Environment(\.colorScheme) private var colorScheme
    private let title: String
    private let chainText: String
    private let typeLabel: String
    private let delayMS: Int?
    private let isCustom: Bool

    public init(
        title: String,
        chainText: String,
        typeLabel: String,
        delayMS: Int? = nil,
        isCustom: Bool = false
    ) {
        self.title = title
        self.chainText = chainText
        self.typeLabel = typeLabel
        self.delayMS = delayMS
        self.isCustom = isCustom
    }

    public var body: some View {
        TsubasaXSurfaceCard(padding: 15) {
            HStack(spacing: TsubasaXSpacing.md) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if isCustom {
                            TsubasaXCapabilityBadge("自定义", tint: TsubasaXPalette.brand(for: colorScheme))
                        }
                    }
                    Text(chainText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: TsubasaXSpacing.sm)

                VStack(alignment: .trailing, spacing: 3) {
                    if let delayMS {
                        LatencyBadgeView(delayMS: delayMS)
                    } else {
                        Text(typeLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tertiary)
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
    }
}

public struct TsubasaXNodeGridTile: View {
    @Environment(\.colorScheme) private var colorScheme
    private let name: String
    private let subtitle: String
    private let delayMS: Int?
    private let isTesting: Bool
    private let isSelected: Bool
    private let isDisabled: Bool

    public init(
        name: String,
        subtitle: String,
        delayMS: Int?,
        isTesting: Bool,
        isSelected: Bool,
        isDisabled: Bool
    ) {
        self.name = name
        self.subtitle = subtitle
        self.delayMS = delayMS
        self.isTesting = isTesting
        self.isSelected = isSelected
        self.isDisabled = isDisabled
    }

    public var body: some View {
        let brand = TsubasaXPalette.brand(for: colorScheme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(brand)
                }
            }

            Spacer(minLength: 0)

            HStack {
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                LatencyBadgeView(delayMS: delayMS, isTesting: isTesting, isDisabled: isDisabled)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            isSelected
                ? brand.opacity(colorScheme == .dark ? 0.16 : 0.10)
                : TsubasaXPalette.cardSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? brand
                        : (colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)),
                    lineWidth: isSelected ? 1.5 : 0.6
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
