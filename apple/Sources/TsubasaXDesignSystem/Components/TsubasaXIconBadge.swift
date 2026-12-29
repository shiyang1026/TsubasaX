import SwiftUI

public enum TsubasaXIconBadgeShape: Sendable, Equatable {
    case roundedRect
    case circle
}

public enum TsubasaXIconBadgeStyle: Sendable, Equatable {
    case gradient
    case soft
    case filled
}

public struct TsubasaXIconBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast

    private let symbol: String
    private let tint: Color
    private let size: CGFloat
    private let style: TsubasaXIconBadgeStyle
    private let shape: TsubasaXIconBadgeShape

    public init(
        _ symbol: String,
        tint: Color,
        size: CGFloat = 28,
        style: TsubasaXIconBadgeStyle = .gradient,
        shape: TsubasaXIconBadgeShape = .roundedRect
    ) {
        self.symbol = symbol
        self.tint = tint
        self.size = size
        self.style = style
        self.shape = shape
    }

    public var body: some View {
        let cornerRadius = size * 0.26
        Image(systemName: symbol)
            .font(.system(size: symbolFontSize, weight: .semibold))
            .foregroundStyle(foregroundColor)
            .frame(width: size, height: size)
            .background {
                badgeBackground(cornerRadius: cornerRadius)
            }
            .overlay {
                badgeBorder(cornerRadius: cornerRadius)
            }
            .accessibilityHidden(true)
    }

    private var symbolFontSize: CGFloat {
        shape == .circle ? size * 0.46 : size * 0.50
    }

    private var foregroundColor: Color {
        switch style {
        case .gradient, .filled:
            return .white
        case .soft:
            return tint
        }
    }

    @ViewBuilder
    private func badgeBackground(cornerRadius: CGFloat) -> some View {
        switch shape {
        case .circle:
            badgeFill.clipShape(Circle())
        case .roundedRect:
            badgeFill.clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
        }
    }

    @ViewBuilder
    private var badgeFill: some View {
        switch style {
        case .gradient:
            LinearGradient(
                colors: [
                    tint.opacity(colorScheme == .dark ? 0.96 : 0.88),
                    tint,
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            .overlay(
                LinearGradient(
                    colors: [Color.white.opacity(0.22), Color.clear],
                    startPoint: .top,
                    endPoint: .center
                )
            )
        case .soft:
            tint.opacity(colorScheme == .dark ? 0.20 : 0.12)
        case .filled:
            tint
        }
    }

    @ViewBuilder
    private func badgeBorder(cornerRadius: CGFloat) -> some View {
        let lineWidth: CGFloat = contrast == .increased ? 1.0 : 0.5
        let strokeColor: Color = switch style {
        case .gradient, .filled:
            Color.white.opacity(colorScheme == .dark ? 0.16 : 0.20)
        case .soft:
            tint.opacity(contrast == .increased ? 0.45 : (colorScheme == .dark ? 0.24 : 0.16))
        }

        switch shape {
        case .circle:
            Circle().strokeBorder(strokeColor, lineWidth: lineWidth)
        case .roundedRect:
            RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
                .strokeBorder(strokeColor, lineWidth: lineWidth)
        }
    }
}
