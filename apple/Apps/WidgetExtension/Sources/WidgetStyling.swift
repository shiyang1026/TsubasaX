import AppIntents
import SwiftUI
import TsubasaXShared
import WidgetKit

enum WidgetPalette {
    static let controlCenterEmerald = Color(red: 0.145, green: 0.720, blue: 0.335)

    static func connected(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.188, green: 0.820, blue: 0.345)
            : Color(red: 0.094, green: 0.561, blue: 0.255)
    }

    static func brand(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.255, green: 0.616, blue: 1.000)
            : Color(red: 0.000, green: 0.420, blue: 0.850)
    }

    static func warning(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.984, green: 0.573, blue: 0.235)
            : Color(red: 0.761, green: 0.255, blue: 0.047)
    }

    static func danger(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 1.000, green: 0.349, blue: 0.369)
            : Color(red: 0.780, green: 0.129, blue: 0.145)
    }

    static func canvasBase(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.086, green: 0.098, blue: 0.122)
            : Color.white
    }

    static func brandBadgeBackdrop(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color(red: 0.945, green: 0.706, blue: 0.145).opacity(0.14)
            : Color(red: 0.945, green: 0.706, blue: 0.145).opacity(0.16)
    }

    static func brandBadgeStroke(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.06)
    }

    static func mutedSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.10)
            : Color.black.opacity(0.06)
    }

    static func modeSelectedFill(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? brand(for: colorScheme).opacity(0.22)
            : brand(for: colorScheme).opacity(0.12)
    }

    static func hairline(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark
            ? Color.white.opacity(0.12)
            : Color.black.opacity(0.09)
    }

    static func statusColor(for state: ConnectionLifecycleState, colorScheme: ColorScheme) -> Color {
        switch state {
        case .connected:
            return connected(for: colorScheme)
        case .degraded:
            return warning(for: colorScheme)
        case .connecting, .authorizing, .recovering, .disconnecting:
            return brand(for: colorScheme)
        case .disconnected:
            return .secondary
        }
    }

    static func latencyColor(for latencyMs: Int?, colorScheme: ColorScheme) -> Color {
        switch LatencyTier.classify(latencyMs) {
        case .good:
            return connected(for: colorScheme)
        case .fair:
            return warning(for: colorScheme)
        case .poor, .timeout:
            return danger(for: colorScheme)
        }
    }
}

extension WidgetSnapshot {
    var isTransitioning: Bool {
        switch state {
        case .authorizing, .connecting, .disconnecting, .recovering:
            return true
        case .connected, .degraded, .disconnected:
            return false
        }
    }

    var statusLabel: String {
        switch state {
        case .connected:
            return "已连接"
        case .degraded:
            return "连接波动"
        case .authorizing, .connecting, .recovering:
            return "连接中"
        case .disconnecting:
            return "断开中"
        case .disconnected:
            return "已断开"
        }
    }

    var hasMeasuredLatency: Bool {
        guard isConnected, let latencyMs = activeLatencyMs else { return false }
        return latencyMs > 0
    }

    var latencyDisplayText: String {
        guard isConnected else { return "未启用隧道" }
        if let latencyMs = activeLatencyMs, latencyMs > 0 {
            return "\(latencyMs) ms"
        }
        return "已就绪"
    }

    var lockScreenSubtitle: String {
        let modeText = "\(shortModeLabel)模式"
        guard isConnected else {
            return "\(modeText) · 未启用隧道"
        }
        if let latencyMs = activeLatencyMs, latencyMs > 0 {
            return "\(modeText) · \(latencyMs) ms"
        }
        return "\(modeText) · 已连接"
    }
}

extension OutboundMode {
    var widgetSymbolName: String {
        switch self {
        case .rule:
            return "arrow.triangle.branch"
        case .global:
            return "globe"
        case .direct:
            return "arrow.right"
        }
    }

    var widgetShortLabel: String {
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

struct WidgetBrandMark: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme

    let size: CGFloat
    let cornerRadius: CGFloat

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        ZStack {
            if renderingMode == .fullColor {
                shape
                    .fill(WidgetPalette.brandBadgeBackdrop(for: colorScheme))
                Image("BrandIcon")
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
                    .padding(3)
                shape
                    .strokeBorder(WidgetPalette.brandBadgeStroke(for: colorScheme), lineWidth: 0.5)
            } else {
                shape
                    .fill(.quaternary)
                Image("TsubasaXMark")
                    .resizable()
                    .scaledToFit()
                    .padding(size * 0.22)
                    .widgetAccentable(true)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}

struct WidgetPowerButton: View {
    @Environment(\.widgetRenderingMode) private var renderingMode
    @Environment(\.colorScheme) private var colorScheme

    let snapshot: WidgetSnapshot

    var body: some View {
        Button(intent: ToggleTunnelIntent()) {
            ZStack {
                Circle()
                    .fill(buttonFill)
                Image(systemName: "power")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(iconStyle)
            }
            .frame(width: 40, height: 40)
            .widgetAccentable(snapshot.isConnected || snapshot.isTransitioning)
        }
        .buttonStyle(.plain)
        .accessibilityLabel(snapshot.isConnected ? "断开代理连接" : "开启代理连接")
    }

    private var buttonFill: Color {
        if renderingMode != .fullColor {
            return snapshot.isConnected || snapshot.isTransitioning
                ? Color.primary.opacity(0.22)
                : Color.primary.opacity(0.10)
        }
        if snapshot.isConnected {
            return WidgetPalette.connected(for: colorScheme)
        }
        if snapshot.isTransitioning {
            return WidgetPalette.brand(for: colorScheme).opacity(0.18)
        }
        return WidgetPalette.mutedSurface(for: colorScheme)
    }

    private var iconStyle: Color {
        if renderingMode != .fullColor {
            return snapshot.isConnected || snapshot.isTransitioning ? .primary : .secondary
        }
        if snapshot.isConnected {
            return .white
        }
        if snapshot.isTransitioning {
            return WidgetPalette.brand(for: colorScheme)
        }
        return .secondary
    }
}

struct WidgetContainerBackground: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.widgetRenderingMode) private var renderingMode

    let isConnected: Bool
    let family: WidgetFamily

    var body: some View {
        switch family {
        case .accessoryCircular, .accessoryRectangular, .accessoryInline:
            Color.clear
        default:
            if renderingMode == .fullColor {
                ZStack {
                    WidgetPalette.canvasBase(for: colorScheme)
                    if isConnected {
                        LinearGradient(
                            colors: [
                                WidgetPalette.connected(for: colorScheme)
                                    .opacity(colorScheme == .dark ? 0.14 : 0.07),
                                Color.clear,
                            ],
                            startPoint: .topTrailing,
                            endPoint: .bottomLeading
                        )
                    }
                }
            } else {
                Color.clear
            }
        }
    }
}
