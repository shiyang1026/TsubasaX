import OroShared
import SwiftUI
#if canImport(UIKit)
import UIKit
#elseif canImport(AppKit)
import AppKit
#endif

public enum OroSpacing {
    public static let xs: CGFloat = 4
    public static let sm: CGFloat = 8
    public static let md: CGFloat = 12
    public static let lg: CGFloat = 16
    public static let xl: CGFloat = 20
    public static let xxl: CGFloat = 24
}

public enum OroRadius {
    public static let badge: CGFloat = 6
    public static let sm: CGFloat = 10
    public static let tile: CGFloat = 14
    public static let card: CGFloat = 20
    public static let pill: CGFloat = 999
}

public enum OroLayout {
    public static let compactReadableMaxWidth: CGFloat = 680
}

public enum OroPalette {
    // Brand Oro Gold (#A16207 light / #F59E0B dark) reserved strictly for brand emphasis & selection.
    public static func prominentBrandFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.706, green: 0.325, blue: 0.035)
            : Color(red: 0.631, green: 0.384, blue: 0.027)
    }

    public static func badgeBlue(for _: ColorScheme) -> Color {
        Color(red: 0.008, green: 0.518, blue: 0.780)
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
            ? Color(red: 0.961, green: 0.620, blue: 0.043)
            : Color(red: 0.631, green: 0.384, blue: 0.027)
    }

    public static func connected(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.188, green: 0.820, blue: 0.345)
            : Color(red: 0.094, green: 0.561, blue: 0.255)
    }

    public static func transitioning(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.220, green: 0.741, blue: 0.973)
            : Color(red: 0.008, green: 0.518, blue: 0.780)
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
            ? Color(red: 0.220, green: 0.741, blue: 0.973)
            : Color(red: 0.008, green: 0.518, blue: 0.780)
    }

    public static func uploadChart(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.961, green: 0.620, blue: 0.043)
            : Color(red: 0.816, green: 0.451, blue: 0.024)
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
            ? Color(red: 0.039, green: 0.047, blue: 0.063)
            : Color(red: 0.949, green: 0.953, blue: 0.969)
    }

    public static func cardSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.118, green: 0.133, blue: 0.161).opacity(0.84)
            : Color.white
    }

    public static func tileSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.165, green: 0.184, blue: 0.220).opacity(0.88)
            : Color(red: 0.945, green: 0.949, blue: 0.965)
    }

    public static func ambientTint(
        state: ConnectionLifecycleState,
        isTCPFallback: Bool,
        colorScheme: ColorScheme
    ) -> Color {
        switch state {
        case .connected:
            return isTCPFallback
                ? warning(for: colorScheme).opacity(colorScheme == .dark ? 0.22 : 0.10)
                : downloadChart(for: colorScheme).opacity(colorScheme == .dark ? 0.28 : 0.11)
        case .degraded:
            return warning(for: colorScheme).opacity(colorScheme == .dark ? 0.24 : 0.10)
        case .connecting, .authorizing, .recovering, .disconnecting:
            return transitioning(for: colorScheme).opacity(colorScheme == .dark ? 0.24 : 0.10)
        case .disconnected:
            return brand(for: colorScheme).opacity(colorScheme == .dark ? 0.12 : 0.05)
        }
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

public extension View {
    @ViewBuilder
    func oroTabBarMinimizeOnScroll() -> some View {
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
}
