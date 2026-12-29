import SwiftUI

public enum TsubasaXGlassShape: Sendable, Equatable {
    case capsule
    case circle
    case roundedRect(CGFloat)
}

public enum TsubasaXGlassButtonProminence: Sendable, Equatable {
    case regular
    case prominent
}

public struct TsubasaXGlassContainer<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(
        spacing: CGFloat = TsubasaXSpacing.sm,
        @ViewBuilder content: () -> Content
    ) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        #if compiler(>=6.2) && (os(iOS) || os(macOS))
        if #available(iOS 26, macOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                content
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

public struct TsubasaXGlassSurfaceModifier: ViewModifier {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private let shape: TsubasaXGlassShape
    private let tint: Color?
    private let interactive: Bool

    public init(
        shape: TsubasaXGlassShape = .roundedRect(TsubasaXRadius.tile),
        tint: Color? = nil,
        interactive: Bool = false
    ) {
        self.shape = shape
        self.tint = tint
        self.interactive = interactive
    }

    public func body(content: Content) -> some View {
        if reduceTransparency {
            opaqueFallback(content: content)
        } else {
            #if compiler(>=6.2) && (os(iOS) || os(macOS))
            if #available(iOS 26, macOS 26, *) {
                nativeGlassSurface(content: content)
            } else {
                materialFallback(content: content)
            }
            #else
            materialFallback(content: content)
            #endif
        }
    }

    #if compiler(>=6.2) && (os(iOS) || os(macOS))
    @available(iOS 26, macOS 26, *)
    @ViewBuilder
    private func nativeGlassSurface(content: Content) -> some View {
        let baseGlass: Glass = {
            var glass = Glass.regular
            if let tint {
                glass = glass.tint(tint.opacity(colorScheme == .dark ? 0.28 : 0.18))
            }
            if interactive {
                glass = glass.interactive()
            }
            return glass
        }()

        switch shape {
        case .capsule:
            content.glassEffect(baseGlass, in: .capsule)
        case .circle:
            content.glassEffect(baseGlass, in: .circle)
        case let .roundedRect(cornerRadius):
            content.glassEffect(baseGlass, in: .rect(cornerRadius: cornerRadius))
        }
    }
    #endif

    @ViewBuilder
    private func materialFallback(content: Content) -> some View {
        let strokeColor = borderColor
        let strokeWidth: CGFloat = contrast == .increased ? 1.0 : 0.6

        switch shape {
        case .capsule:
            content
                .background(.ultraThinMaterial, in: Capsule())
                .background {
                    if let tint {
                        Capsule().fill(tint.opacity(colorScheme == .dark ? 0.18 : 0.10))
                    }
                }
                .overlay(Capsule().strokeBorder(strokeColor, lineWidth: strokeWidth))
        case .circle:
            content
                .background(.ultraThinMaterial, in: Circle())
                .background {
                    if let tint {
                        Circle().fill(tint.opacity(colorScheme == .dark ? 0.18 : 0.10))
                    }
                }
                .overlay(Circle().strokeBorder(strokeColor, lineWidth: strokeWidth))
        case let .roundedRect(cornerRadius):
            let roundedShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content
                .background(.ultraThinMaterial, in: roundedShape)
                .background {
                    if let tint {
                        roundedShape.fill(tint.opacity(colorScheme == .dark ? 0.18 : 0.10))
                    }
                }
                .overlay(roundedShape.strokeBorder(strokeColor, lineWidth: strokeWidth))
        }
    }

    @ViewBuilder
    private func opaqueFallback(content: Content) -> some View {
        let baseFill = TsubasaXPalette.elevatedCardSurface(for: colorScheme)
        let strokeColor = borderColor
        let strokeWidth: CGFloat = contrast == .increased ? 1.25 : 0.8

        switch shape {
        case .capsule:
            content
                .background(baseFill, in: Capsule())
                .overlay(Capsule().strokeBorder(strokeColor, lineWidth: strokeWidth))
        case .circle:
            content
                .background(baseFill, in: Circle())
                .overlay(Circle().strokeBorder(strokeColor, lineWidth: strokeWidth))
        case let .roundedRect(cornerRadius):
            let roundedShape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            content
                .background(baseFill, in: roundedShape)
                .overlay(roundedShape.strokeBorder(strokeColor, lineWidth: strokeWidth))
        }
    }

    private var borderColor: Color {
        if let tint, contrast != .increased {
            return tint.opacity(colorScheme == .dark ? 0.30 : 0.22)
        }
        let base = colorScheme == .dark ? Color.white : Color.black
        let opacity: Double = if contrast == .increased {
            colorScheme == .dark ? 0.36 : 0.28
        } else {
            colorScheme == .dark ? 0.14 : 0.08
        }
        return base.opacity(opacity)
    }
}

public struct TsubasaXFallbackGlassButtonStyle: ButtonStyle {
    private let prominence: TsubasaXGlassButtonProminence
    private let tint: Color?
    private let cornerRadius: CGFloat

    public init(
        prominence: TsubasaXGlassButtonProminence = .regular,
        tint: Color? = nil,
        cornerRadius: CGFloat = TsubasaXRadius.tile
    ) {
        self.prominence = prominence
        self.tint = tint
        self.cornerRadius = cornerRadius
    }

    public func makeBody(configuration: Configuration) -> some View {
        TsubasaXFallbackGlassButtonBody(
            configuration: configuration,
            prominence: prominence,
            tint: tint,
            cornerRadius: cornerRadius
        )
    }
}

private struct TsubasaXFallbackGlassButtonBody: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    let configuration: ButtonStyleConfiguration
    let prominence: TsubasaXGlassButtonProminence
    let tint: Color?
    let cornerRadius: CGFloat

    var body: some View {
        let resolvedTint = tint ?? TsubasaXPalette.prominentBrandFill(for: colorScheme)
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        configuration.label
            .foregroundStyle(prominence == .prominent ? Color.white : resolvedTint)
            .background {
                if prominence == .prominent {
                    shape.fill(resolvedTint)
                } else if reduceTransparency {
                    shape.fill(TsubasaXPalette.tileSurface(for: colorScheme))
                } else {
                    shape
                        .fill(.ultraThinMaterial)
                        .overlay(shape.fill(resolvedTint.opacity(colorScheme == .dark ? 0.16 : 0.10)))
                }
            }
            .overlay {
                if prominence == .regular {
                    shape.strokeBorder(
                        resolvedTint.opacity(contrast == .increased ? 0.45 : (colorScheme == .dark ? 0.24 : 0.16)),
                        lineWidth: contrast == .increased ? 1.0 : 0.6
                    )
                }
            }
            .scaleEffect(configuration.isPressed && !reduceMotion ? 0.97 : 1.0)
            .opacity(configuration.isPressed ? 0.88 : 1.0)
            .animation(.easeOut(duration: 0.14), value: configuration.isPressed)
    }
}

public extension View {
    func tsubasaxGlassSurface(
        shape: TsubasaXGlassShape = .roundedRect(TsubasaXRadius.tile),
        tint: Color? = nil,
        interactive: Bool = false
    ) -> some View {
        modifier(TsubasaXGlassSurfaceModifier(shape: shape, tint: tint, interactive: interactive))
    }

    @ViewBuilder
    func tsubasaxGlassButtonStyle(
        _ prominence: TsubasaXGlassButtonProminence = .regular,
        tint: Color? = nil,
        cornerRadius: CGFloat = TsubasaXRadius.tile
    ) -> some View {
        #if compiler(>=6.2) && (os(iOS) || os(macOS))
        if #available(iOS 26, macOS 26, *) {
            switch prominence {
            case .regular:
                if let tint {
                    buttonStyle(.glass)
                        .tint(tint)
                } else {
                    buttonStyle(.glass)
                }
            case .prominent:
                if let tint {
                    buttonStyle(.glassProminent)
                        .tint(tint)
                } else {
                    buttonStyle(.glassProminent)
                }
            }
        } else {
            buttonStyle(
                TsubasaXFallbackGlassButtonStyle(
                    prominence: prominence,
                    tint: tint,
                    cornerRadius: cornerRadius
                )
            )
        }
        #else
        buttonStyle(
            TsubasaXFallbackGlassButtonStyle(
                prominence: prominence,
                tint: tint,
                cornerRadius: cornerRadius
            )
        )
        #endif
    }
}
