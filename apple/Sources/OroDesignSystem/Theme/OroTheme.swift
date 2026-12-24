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
    public static let sm: CGFloat = 10
    public static let md: CGFloat = 14
    public static let lg: CGFloat = 22
    public static let pill: CGFloat = 999
}

public enum OroLayout {
    public static let compactReadableMaxWidth: CGFloat = 680
    public static let telemetryReadableMaxWidth: CGFloat = 860
}

public enum OroPalette {
    // Brand Oro Gold aligned with Oro Alabaster (#A16207) / Oro Carbon (#F59E0B), reserved for brand emphasis.
    public static func brand(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.961, green: 0.620, blue: 0.043)
            : Color(red: 0.631, green: 0.384, blue: 0.027)
    }

    public static func connected(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.133, green: 0.773, blue: 0.369)
            : Color(red: 0.082, green: 0.502, blue: 0.239)
    }

    public static func transitioning(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.220, green: 0.741, blue: 0.973)
            : Color(red: 0.008, green: 0.518, blue: 0.780)
    }

    // Distinct warm amber-orange decoupled from brand gold so warnings never look like primary controls.
    public static func warning(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.984, green: 0.573, blue: 0.235)
            : Color(red: 0.761, green: 0.255, blue: 0.047)
    }

    public static func danger(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.973, green: 0.443, blue: 0.443)
            : Color(red: 0.725, green: 0.110, blue: 0.110)
    }

    public static func downloadChart(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.961, green: 0.620, blue: 0.043)
            : Color(red: 0.706, green: 0.325, blue: 0.035)
    }

    public static func uploadChart(for colorScheme: ColorScheme) -> Color {
        transitioning(for: colorScheme)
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

    public static var groupedBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .systemGroupedBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .windowBackgroundColor)
        #else
        Color.clear
        #endif
    }

    public static var cardBackground: Color {
        #if canImport(UIKit)
        Color(uiColor: .secondarySystemGroupedBackground)
        #elseif canImport(AppKit)
        Color(nsColor: .controlBackgroundColor)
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
            return "规则模式"
        case .global:
            return "全局模式"
        case .direct:
            return "直连模式"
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
            return "正在请求 VPN 权限…"
        case .connecting:
            return "正在连接…"
        case .connected:
            return isTCPFallback ? "已连接 · 兼容模式" : "已连接"
        case .degraded:
            return isTCPFallback ? "已连接 · 兼容模式" : "网络波动"
        case .disconnecting:
            return "正在断开…"
        case .recovering:
            return "正在恢复网络…"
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
            return "连接超时"
        }
    }
}

// Encapsulates iOS 26 / macOS 26 Liquid Glass modifiers strictly for floating controls,
// falling back cleanly to system materials on iOS 17-25 / macOS 14-25 and Xcode 16 SDKs.
public struct OroFloatingGlassModifier: ViewModifier {
    private let interactive: Bool

    public init(interactive: Bool = false) {
        self.interactive = interactive
    }

    public func body(content: Content) -> some View {
        #if compiler(>=6.2) && os(iOS)
        if #available(iOS 26, *) {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
        } else {
            fallbackCapsule(content)
        }
        #elseif compiler(>=6.2) && os(macOS)
        if #available(macOS 26, *) {
            content.glassEffect(interactive ? .regular.interactive() : .regular, in: Capsule())
        } else {
            fallbackCapsule(content)
        }
        #else
        fallbackCapsule(content)
        #endif
    }

    private func fallbackCapsule(_ content: Content) -> some View {
        content
            .background(.regularMaterial, in: Capsule())
            .overlay(Capsule().strokeBorder(.quaternary, lineWidth: 0.5))
    }
}

public extension View {
    func oroFloatingGlass(interactive: Bool = false) -> some View {
        modifier(OroFloatingGlassModifier(interactive: interactive))
    }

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
