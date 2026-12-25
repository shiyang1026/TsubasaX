import SwiftUI
import TsubasaXShared
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum TsubasaXSpacing {
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 12
    public static let lg: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
}

public enum TsubasaXRadius {
    public static let badge: CGFloat = 6
    public static let sm: CGFloat = 10
    public static let tile: CGFloat = 14
    public static let card: CGFloat = 20
    public static let pill: CGFloat = 999
}

public enum TsubasaXLayout {
    public static let compactReadableMaxWidth: CGFloat = 680
}

public enum TsubasaXPalette {
    // Glacier Blue (#006BD9 light / #419DFF dark) reserved for brand emphasis, focus & selection.
    public static func prominentBrandFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.000, green: 0.440, blue: 0.880)
            : Color(red: 0.000, green: 0.420, blue: 0.850)
    }

    public static func badgeBlue(for _: ColorScheme) -> Color {
        Color(red: 0.000, green: 0.440, blue: 0.880)
    }

    public static func badgeGreen(for _: ColorScheme) -> Color {
        Color(red: 0.086, green: 0.576, blue: 0.255)
    }

    public static func badgeGold(for _: ColorScheme) -> Color {
        Color(red: 0.706, green: 0.392, blue: 0.035)
    }

    public static func badgeOrange(for _: ColorScheme) -> Color {
        Color(red: 0.780, green: 0.310, blue: 0.055)
    }

    public static func badgeRed(for _: ColorScheme) -> Color {
        Color(red: 0.800, green: 0.165, blue: 0.180)
    }

    public static func brand(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.255, green: 0.616, blue: 1.000)
            : Color(red: 0.000, green: 0.420, blue: 0.850)
    }

    public static func powerIconOnWhite() -> Color {
        Color(red: 0.000, green: 0.420, blue: 0.850)
    }

    public static func connected(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.188, green: 0.820, blue: 0.345)
            : Color(red: 0.094, green: 0.561, blue: 0.255)
    }

    public static func transitioning(for colorScheme: ColorScheme) -> Color {
        brand(for: colorScheme)
    }

    public static func warning(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.984, green: 0.573, blue: 0.235)
            : Color(red: 0.761, green: 0.255, blue: 0.047)
    }

    public static func danger(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 1.000, green: 0.349, blue: 0.369)
            : Color(red: 0.780, green: 0.129, blue: 0.145)
    }

    public static func downloadChart(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.240, green: 0.750, blue: 0.985)
            : Color(red: 0.008, green: 0.455, blue: 0.740)
    }

    public static func uploadChart(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.520, green: 0.640, blue: 0.990)
            : Color(red: 0.310, green: 0.410, blue: 0.820)
    }

    public static func statusColor(for state: ConnectionLifecycleState, colorScheme: ColorScheme) -> Color {
        switch state {
        case .connected:
            return connected(for: colorScheme)
        case .degraded:
            return warning(for: colorScheme)
        case .connecting, .authorizing, .recovering, .disconnecting:
            return transitioning(for: colorScheme)
        case .disconnected:
            return .secondary
        }
    }

    public static func latencyColor(for tier: LatencyTier, colorScheme: ColorScheme) -> Color {
        switch tier {
        case .good:
            return connected(for: colorScheme)
        case .fair:
            return warning(for: colorScheme)
        case .poor, .timeout:
            return danger(for: colorScheme)
        }
    }

    public static func canvasBackground(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.035, green: 0.043, blue: 0.059)
            : Color(red: 0.949, green: 0.955, blue: 0.972)
    }

    public static func cardSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.112, green: 0.126, blue: 0.155).opacity(0.84)
            : Color.white
    }

    public static func elevatedCardSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.135, green: 0.153, blue: 0.188).opacity(0.86)
            : Color.white
    }

    public static func tileSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.165, green: 0.184, blue: 0.220).opacity(0.88)
            : Color(red: 0.945, green: 0.949, blue: 0.965)
    }

    public static func ambientGradientColors(
        state: ConnectionLifecycleState,
        isTCPFallback: Bool,
        colorScheme: ColorScheme
    ) -> [Color] {
        let isDark = colorScheme == .dark
        switch state {
        case .connected where !isTCPFallback:
            if isDark {
                return [
                    Color(red: 0.14, green: 0.48, blue: 0.88).opacity(0.28),
                    Color(red: 0.08, green: 0.72, blue: 0.78).opacity(0.12),
                    .clear,
                ]
            }
            return [Color(red: 0.05, green: 0.48, blue: 0.88).opacity(0.11), .clear]
        case .connected, .degraded:
            return [warning(for: colorScheme).opacity(isDark ? 0.24 : 0.10), .clear]
        case .connecting, .authorizing, .recovering, .disconnecting:
            return [brand(for: colorScheme).opacity(isDark ? 0.24 : 0.10), .clear]
        case .disconnected:
            return [brand(for: colorScheme).opacity(isDark ? 0.12 : 0.06), .clear]
        }
    }

    public static func ambientTint(
        state: ConnectionLifecycleState,
        isTCPFallback: Bool,
        colorScheme: ColorScheme
    ) -> Color {
        ambientGradientColors(state: state, isTCPFallback: isTCPFallback, colorScheme: colorScheme)
            .first ?? .clear
    }

    public static var groupedBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGroupedBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.clear
        #endif
    }

    public static var subtleFill: Color {
        #if canImport(UIKit)
        Color(uiColor: .tertiarySystemFill)
        #elseif canImport(AppKit)
        Color(nsColor: .quaternaryLabelColor).opacity(0.25)
        #else
        Color.secondary.opacity(0.12)
        #endif
    }

    public static var hairlineSeparator: Color {
        #if canImport(UIKit)
        Color(uiColor: .separator)
        #elseif canImport(AppKit)
        Color(nsColor: .separatorColor)
        #else
        Color.secondary.opacity(0.25)
        #endif
    }
}

public extension ThemePreference {
    var preferredColorScheme: ColorScheme? {
        switch self {
        case .system:
            return nil
        case .light:
            return .light
        case .dark:
            return .dark
        }
    }

    var displayTitle: String {
        switch self {
        case .system:
            return "跟随系统"
        case .light:
            return "浅色"
        case .dark:
            return "深色"
        }
    }
}

public extension OutboundMode {
    var displayTitle: String {
        switch self {
        case .rule:
            return "规则分流"
        case .global:
            return "全局代理"
        case .direct:
            return "全局直连"
        }
    }

    var shortTitle: String {
        switch self {
        case .rule:
            return "规则"
        case .global:
            return "全局"
        case .direct:
            return "直连"
        }
    }
}

public extension ConnectionLifecycleState {
    func displayTitle(isTCPFallback: Bool = false) -> String {
        switch self {
        case .disconnected:
            return "未连接"
        case .authorizing:
            return "授权中"
        case .connecting:
            return "连接中"
        case .connected:
            return isTCPFallback ? "兼容模式" : "运行中"
        case .degraded:
            return isTCPFallback ? "兼容模式" : "网络波动"
        case .disconnecting:
            return "断开中"
        case .recovering:
            return "恢复中"
        }
    }

    func symbolName(isTCPFallback: Bool = false) -> String {
        switch self {
        case .disconnected:
            return "power"
        case .authorizing, .connecting, .disconnecting, .recovering:
            return "arrow.triangle.2.circlepath"
        case .connected:
            return isTCPFallback ? "exclamationmark.triangle.fill" : "checkmark.circle.fill"
        case .degraded:
            return "exclamationmark.triangle.fill"
        }
    }
}

public extension LatencyTier {
    var symbolName: String {
        switch self {
        case .good:
            return "bolt.fill"
        case .fair:
            return "gauge.medium"
        case .poor:
            return "tortoise.fill"
        case .timeout:
            return "xmark.circle"
        }
    }

    var accessibilityDescription: String {
        switch self {
        case .good:
            return "延迟低"
        case .fair:
            return "延迟中等"
        case .poor:
            return "延迟较高"
        case .timeout:
            return "超时"
        }
    }
}

public enum TsubasaXControlDensity: Sendable, Equatable {
    case mobile
    case desktop

    public var cardPadding: CGFloat {
        switch self {
        case .mobile:
            return TsubasaXSpacing.lg
        case .desktop:
            return 14
        }
    }

    public var rowMinHeight: CGFloat {
        switch self {
        case .mobile:
            return 44
        case .desktop:
            return 28
        }
    }
}

public extension View {
    @ViewBuilder
    func tsubasaxTabBarMinimizeOnScroll() -> some View {
        #if compiler(>=6.2) && os(iOS)
        if #available(iOS 26, *) {
            tabBarMinimizeBehavior(.onScrollDown)
        } else {
            self
        }
        #else
        self
        #endif
    }

    @ViewBuilder
    func tsubasaxFloatingGlassSurface(cornerRadius: CGFloat = 14, interactive: Bool = false) -> some View {
        #if compiler(>=6.2) && (os(iOS) || os(macOS))
        if #available(iOS 26, macOS 26, *) {
            if interactive {
                glassEffect(.regular.interactive(), in: .rect(cornerRadius: cornerRadius))
            } else {
                glassEffect(.regular, in: .rect(cornerRadius: cornerRadius))
            }
        } else {
            background(
                .regularMaterial,
                in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
            )
        }
        #else
        background(
            .regularMaterial,
            in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        )
        #endif
    }
}
