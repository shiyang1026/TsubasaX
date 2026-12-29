import SwiftUI

public struct TsubasaXStatusPill: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private let title: String
    private let symbol: String?
    private let tint: Color
    private let prominent: Bool

    public init(
        _ title: String,
        symbol: String? = nil,
        tint: Color,
        prominent: Bool = false
    ) {
        self.title = title
        self.symbol = symbol
        self.tint = tint
        self.prominent = prominent
    }

    public var body: some View {
        HStack(spacing: 4) {
            if let symbol, !symbol.isEmpty {
                Image(systemName: symbol)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
            }
            Text(title)
                .font(.caption.weight(.semibold))
                .monospacedDigit()
                .lineLimit(1)
        }
        .foregroundStyle(prominent ? Color.white : tint)
        .padding(.horizontal, 9)
        .padding(.vertical, 4)
        .background(
            prominent
                ? tint
                : tint.opacity(colorScheme == .dark ? 0.22 : 0.13),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(
                    tint.opacity(contrast == .increased ? 0.55 : (prominent ? 0 : 0.22)),
                    lineWidth: contrast == .increased ? 1.0 : 0.5
                )
        )
        .fixedSize(horizontal: true, vertical: false)
    }
}

public struct TsubasaXHeroActionButton: View {
    private let title: String
    private let symbol: String?
    private let prominence: TsubasaXGlassButtonProminence
    private let tint: Color?
    private let isDisabled: Bool
    private let action: @MainActor () -> Void

    public init(
        _ title: String,
        symbol: String? = nil,
        prominence: TsubasaXGlassButtonProminence = .regular,
        tint: Color? = nil,
        isDisabled: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.prominence = prominence
        self.tint = tint
        self.isDisabled = isDisabled
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 6) {
                if let symbol, !symbol.isEmpty {
                    Image(systemName: symbol)
                        .font(.subheadline.weight(.semibold))
                        .accessibilityHidden(true)
                }
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }
            .frame(maxWidth: .infinity, minHeight: 42)
            .padding(.horizontal, TsubasaXSpacing.md)
            .contentShape(RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous))
        }
        .tsubasaxGlassButtonStyle(prominence, tint: tint, cornerRadius: TsubasaXRadius.tile)
        .disabled(isDisabled)
    }
}

public struct TsubasaXHeroHeaderCard<Actions: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let symbol: String
    private let symbolTint: Color
    private let symbolStyle: TsubasaXIconBadgeStyle
    private let symbolShape: TsubasaXIconBadgeShape
    private let title: String
    private let subtitle: String?
    private let statusTitle: String?
    private let statusSymbol: String?
    private let statusTint: Color
    private let badges: [String]
    private let hasActions: Bool
    private let actions: Actions

    public init(
        symbol: String,
        symbolTint: Color,
        symbolStyle: TsubasaXIconBadgeStyle = .soft,
        symbolShape: TsubasaXIconBadgeShape = .roundedRect,
        title: String,
        subtitle: String? = nil,
        statusTitle: String? = nil,
        statusSymbol: String? = nil,
        statusTint: Color = .secondary,
        badges: [String] = [],
        @ViewBuilder actions: () -> Actions
    ) {
        self.symbol = symbol
        self.symbolTint = symbolTint
        self.symbolStyle = symbolStyle
        self.symbolShape = symbolShape
        self.title = title
        self.subtitle = subtitle
        self.statusTitle = statusTitle
        self.statusSymbol = statusSymbol
        self.statusTint = statusTint
        self.badges = badges
        hasActions = Actions.self != EmptyView.self
        self.actions = actions()
    }

    public var body: some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg, elevated: true) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                headerContent
                if hasStatusOrBadges {
                    statusBadgeRow
                }
                if hasActions {
                    TsubasaXGlassContainer(spacing: TsubasaXSpacing.sm) {
                        actions
                    }
                    .padding(.top, 2)
                }
            }
        }
        .background(
            LinearGradient(
                colors: [
                    symbolTint.opacity(colorScheme == .dark ? 0.14 : 0.06),
                    .clear,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            ),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.card, style: .continuous)
        )
    }

    private var hasStatusOrBadges: Bool {
        (statusTitle?.isEmpty == false) || !badges.isEmpty
    }

    @ViewBuilder
    private var headerContent: some View {
        if dynamicTypeSize.isAccessibilitySize {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                TsubasaXIconBadge(symbol, tint: symbolTint, size: 52, style: symbolStyle, shape: symbolShape)
                titleBlock
            }
        } else {
            HStack(alignment: .center, spacing: 14) {
                TsubasaXIconBadge(symbol, tint: symbolTint, size: 52, style: symbolStyle, shape: symbolShape)
                titleBlock
                Spacer(minLength: 0)
            }
        }
    }

    private var titleBlock: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.title3.weight(.bold))
                .foregroundStyle(.primary)
                .lineLimit(2)

            if let subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.footnote.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var statusBadgeRow: some View {
        HStack(spacing: TsubasaXSpacing.sm) {
            if let statusTitle, !statusTitle.isEmpty {
                TsubasaXStatusPill(statusTitle, symbol: statusSymbol, tint: statusTint)
            }
            ForEach(badges, id: \.self) { badge in
                TsubasaXCapabilityBadge(badge, tint: .secondary)
            }
            Spacer(minLength: 0)
        }
    }
}

public extension TsubasaXHeroHeaderCard where Actions == EmptyView {
    init(
        symbol: String,
        symbolTint: Color,
        symbolStyle: TsubasaXIconBadgeStyle = .soft,
        symbolShape: TsubasaXIconBadgeShape = .roundedRect,
        title: String,
        subtitle: String? = nil,
        statusTitle: String? = nil,
        statusSymbol: String? = nil,
        statusTint: Color = .secondary,
        badges: [String] = []
    ) {
        self.init(
            symbol: symbol,
            symbolTint: symbolTint,
            symbolStyle: symbolStyle,
            symbolShape: symbolShape,
            title: title,
            subtitle: subtitle,
            statusTitle: statusTitle,
            statusSymbol: statusSymbol,
            statusTint: statusTint,
            badges: badges
        ) {
            EmptyView()
        }
    }
}
