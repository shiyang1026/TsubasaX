import SwiftUI

public struct OroSurfaceCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private let padding: CGFloat
    private let content: Content

    public init(padding: CGFloat = OroSpacing.lg, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.content = content()
    }

    public var body: some View {
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                OroPalette.cardSurface(for: colorScheme),
                in: RoundedRectangle(cornerRadius: OroRadius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: OroRadius.card, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark
                            ? Color.white.opacity(contrast == .increased ? 0.24 : 0.09)
                            : Color.black.opacity(contrast == .increased ? 0.16 : 0.04),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
    }
}

public struct OroIconBadge: View {
    private let symbol: String
    private let tint: Color
    private let size: CGFloat

    public init(_ symbol: String, tint: Color, size: CGFloat = 28) {
        self.symbol = symbol
        self.tint = tint
        self.size = size
    }

    public var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.5, weight: .semibold))
            .foregroundStyle(.white)
            .frame(width: size, height: size)
            .background(tint, in: RoundedRectangle(cornerRadius: size * 0.26, style: .continuous))
            .accessibilityHidden(true)
    }
}

public extension View {
    func oroReadableWidth(_ maxWidth: CGFloat = OroLayout.compactReadableMaxWidth) -> some View {
        frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}
