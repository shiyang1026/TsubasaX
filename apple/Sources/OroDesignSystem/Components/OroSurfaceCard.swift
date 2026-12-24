import SwiftUI

public struct OroSurfaceCard<Content: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    private let padding: CGFloat
    private let elevated: Bool
    private let content: Content

    public init(
        padding: CGFloat = OroSpacing.lg,
        elevated: Bool = false,
        @ViewBuilder content: () -> Content
    ) {
        self.padding = padding
        self.elevated = elevated
        self.content = content()
    }

    public var body: some View {
        let fill = elevated
            ? OroPalette.elevatedCardSurface(for: colorScheme)
            : OroPalette.cardSurface(for: colorScheme)
        let topOpacity: Double = if colorScheme == .dark {
            contrast == .increased ? 0.28 : (elevated ? 0.18 : 0.12)
        } else {
            contrast == .increased ? 0.18 : 0.03
        }
        let bottomOpacity: Double = if colorScheme == .dark {
            contrast == .increased ? 0.14 : 0.03
        } else {
            contrast == .increased ? 0.22 : 0.07
        }
        let borderGradient = LinearGradient(
            colors: colorScheme == .dark
                ? [Color.white.opacity(topOpacity), Color.white.opacity(bottomOpacity)]
                : [Color.black.opacity(topOpacity), Color.black.opacity(bottomOpacity)],
            startPoint: .top,
            endPoint: .bottom
        )

        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                fill,
                in: RoundedRectangle(cornerRadius: OroRadius.card, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: OroRadius.card, style: .continuous)
                    .strokeBorder(borderGradient, lineWidth: contrast == .increased ? 1 : 0.75)
            )
            .modifier(LightSurfaceElevationModifier(enabled: colorScheme != .dark))
    }
}

private struct LightSurfaceElevationModifier: ViewModifier {
    let enabled: Bool

    func body(content: Content) -> some View {
        if enabled {
            content.shadow(color: .black.opacity(0.035), radius: 10, y: 4)
        } else {
            content
        }
    }
}

// Tactile press style for hero power toggle: crisp 130ms compression and spring recovery.
public struct OroPowerButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        OroPowerButtonStyleBody(configuration: configuration)
    }
}

private struct OroPowerButtonStyleBody: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let configuration: ButtonStyleConfiguration

    var body: some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.92 : 1.0)
            .opacity(configuration.isPressed ? 0.94 : 1.0)
            .animation(
                configuration.isPressed
                    ? .easeOut(duration: 0.13)
                    : (reduceMotion ? .easeOut(duration: 0.15) : .spring(duration: 0.30, bounce: 0.14)),
                value: configuration.isPressed
            )
    }
}

// Lightweight tactile press style for cards, tiles, and header controls.
public struct OroCardPressButtonStyle: ButtonStyle {
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        OroCardPressButtonStyleBody(configuration: configuration)
    }
}

private struct OroCardPressButtonStyleBody: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let configuration: ButtonStyleConfiguration

    var body: some View {
        configuration.label
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.975 : 1.0)
            .opacity(configuration.isPressed ? 0.92 : 1.0)
            .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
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
