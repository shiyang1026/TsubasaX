import SwiftUI

public struct OroSurfaceCard<Content: View>: View {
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
            .background(OroPalette.cardBackground, in: RoundedRectangle(cornerRadius: OroRadius.md, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: OroRadius.md, style: .continuous)
                    .strokeBorder(
                        OroPalette.hairlineSeparator.opacity(contrast == .increased ? 0.65 : 0.28),
                        lineWidth: contrast == .increased ? 1 : 0.5
                    )
            )
    }
}

public extension View {
    func oroReadableWidth(_ maxWidth: CGFloat = OroLayout.compactReadableMaxWidth) -> some View {
        frame(maxWidth: maxWidth)
            .frame(maxWidth: .infinity, alignment: .center)
    }
}
