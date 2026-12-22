import OroShared
import SwiftUI

public enum OroPalette {
    // Brand Oro Gold aligned with Windows Oro Alabaster (#A16207) / Oro Carbon (#F59E0B).
    public static func accent(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.961, green: 0.620, blue: 0.043)
            : Color(red: 0.631, green: 0.384, blue: 0.027)
    }

    public static func downloadChart(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.961, green: 0.620, blue: 0.043)
            : Color(red: 0.761, green: 0.471, blue: 0.012)
    }

    public static func uploadChart(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.220, green: 0.741, blue: 0.973)
            : Color(red: 0.008, green: 0.518, blue: 0.780)
    }

    public static func statusColor(for state: ConnectionLifecycleState, colorScheme: ColorScheme) -> Color {
        switch state {
        case .connected:
            return colorScheme == .dark
                ? Color(red: 0.133, green: 0.773, blue: 0.369)
                : Color(red: 0.082, green: 0.502, blue: 0.239)
        case .degraded:
            return accent(for: colorScheme)
        case .connecting, .authorizing, .recovering, .disconnecting:
            return uploadChart(for: colorScheme)
        case .disconnected:
            return .secondary
        }
    }

    public static func latencyColor(for tier: LatencyTier, colorScheme: ColorScheme) -> Color {
        switch tier {
        case .good:
            return statusColor(for: .connected, colorScheme: colorScheme)
        case .fair:
            return accent(for: colorScheme)
        case .poor, .timeout:
            return colorScheme == .dark
                ? Color(red: 0.973, green: 0.443, blue: 0.443)
                : Color(red: 0.725, green: 0.110, blue: 0.110)
        }
    }

    public static func errorColor(for colorScheme: ColorScheme) -> Color {
        latencyColor(for: .poor, colorScheme: colorScheme)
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
            return "连接中…"
        case .connected:
            return isTCPFallback ? "已连接 · TCP 回落" : "已连接 · UDP"
        case .degraded:
            return isTCPFallback ? "已连接 · TCP 回落" : "链路降级"
        case .disconnecting:
            return "正在断开…"
        case .recovering:
            return "正在恢复网络…"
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

public struct OroGlassControlGroup<Content: View>: View {
    private let spacing: CGFloat
    private let content: Content

    public init(spacing: CGFloat = 12, @ViewBuilder content: () -> Content) {
        self.spacing = spacing
        self.content = content()
    }

    public var body: some View {
        #if compiler(>=6.2) && os(iOS)
        if #available(iOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                HStack(spacing: spacing) {
                    content
                }
            }
        } else {
            HStack(spacing: spacing) {
                content
            }
        }
        #elseif compiler(>=6.2) && os(macOS)
        if #available(macOS 26, *) {
            GlassEffectContainer(spacing: spacing) {
                HStack(spacing: spacing) {
                    content
                }
            }
        } else {
            HStack(spacing: spacing) {
                content
            }
        }
        #else
        HStack(spacing: spacing) {
            content
        }
        #endif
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
