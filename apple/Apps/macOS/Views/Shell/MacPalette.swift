import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

enum MacPalette {
    static func brand(_ scheme: ColorScheme) -> Color {
        TsubasaXPalette.brand(for: scheme)
    }

    static func prominentFill(_ scheme: ColorScheme) -> Color {
        TsubasaXPalette.prominentBrandFill(for: scheme)
    }

    static func connected(_ scheme: ColorScheme) -> Color {
        TsubasaXPalette.connected(for: scheme)
    }

    static func warning(_ scheme: ColorScheme) -> Color {
        TsubasaXPalette.warning(for: scheme)
    }

    static func danger(_ scheme: ColorScheme) -> Color {
        TsubasaXPalette.danger(for: scheme)
    }

    static func downloadChart(_ scheme: ColorScheme) -> Color {
        TsubasaXPalette.downloadChart(for: scheme)
    }

    static func uploadChart(_ scheme: ColorScheme) -> Color {
        TsubasaXPalette.uploadChart(for: scheme)
    }

    static func latency(_ delayMS: Int?, _ scheme: ColorScheme) -> Color {
        TsubasaXPalette.latencyColor(for: LatencyTier.classify(delayMS), colorScheme: scheme)
    }

    static func canvas(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.055, green: 0.063, blue: 0.082)
            : Color(red: 0.949, green: 0.955, blue: 0.972)
    }

    static func windowBackground(_ scheme: ColorScheme) -> Color {
        scheme == .dark
            ? Color(red: 0.082, green: 0.092, blue: 0.114)
            : Color(red: 0.962, green: 0.966, blue: 0.978)
    }

    static func cardSurface(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color(red: 0.118, green: 0.132, blue: 0.162) : .white
    }

    static func sidebarFill(_ scheme: ColorScheme, reduceTransparency: Bool) -> Color {
        if reduceTransparency {
            return scheme == .dark ? Color(red: 0.118, green: 0.132, blue: 0.162) : .white
        }
        return scheme == .dark
            ? Color(red: 0.125, green: 0.142, blue: 0.175).opacity(0.76)
            : Color.white.opacity(0.74)
    }

    static func glassControlFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.085) : Color.white.opacity(0.76)
    }

    static func subtleFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.07) : Color.black.opacity(0.045)
    }

    static func insetFill(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.035) : Color.black.opacity(0.03)
    }

    static func separator(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.08)
    }

    static func primaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.94) : Color(red: 0.08, green: 0.10, blue: 0.14)
    }

    static func secondaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.60) : Color(red: 0.34, green: 0.38, blue: 0.45)
    }

    static func tertiaryText(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.38) : Color(red: 0.50, green: 0.54, blue: 0.60)
    }

    static func zebraStripe(_ scheme: ColorScheme) -> Color {
        scheme == .dark ? Color.white.opacity(0.02) : Color.black.opacity(0.018)
    }

    static func ambientWash(_ scheme: ColorScheme) -> Color {
        brand(scheme).opacity(scheme == .dark ? 0.15 : 0.07)
    }
}

// SwiftUI and AppKit (traffic lights) share one duration and curve so the sidebar, the detail column
// and the window buttons move as a single gesture.
enum MacMotion {
    struct Curve {
        let x1: Float
        let y1: Float
        let x2: Float
        let y2: Float
    }

    static let sidebarDuration: Double = 0.34
    static let sidebarCurve = Curve(x1: 0.22, y1: 1.0, x2: 0.36, y2: 1.0)
    static let sidebar = Animation.timingCurve(
        Double(sidebarCurve.x1),
        Double(sidebarCurve.y1),
        Double(sidebarCurve.x2),
        Double(sidebarCurve.y2),
        duration: sidebarDuration
    )
}

enum MacLayout {
    static let sidebarWidth: CGFloat = 204
    static let sidebarInset: CGFloat = 10
    static let headerHeight: CGFloat = 52
    static let pageHorizontalPadding: CGFloat = 22
    static let pageBottomPadding: CGFloat = 20
    static let minWindowWidth: CGFloat = 880
    static let minWindowHeight: CGFloat = 580
    static let defaultWindowWidth: CGFloat = 1080
    static let defaultWindowHeight: CGFloat = 700
}
