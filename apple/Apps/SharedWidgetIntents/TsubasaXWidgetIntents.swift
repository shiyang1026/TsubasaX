import AppIntents
import Foundation
import TsubasaXShared
#if TSUBASAX_WIDGET_EXTENSION
import OSLog
#endif

#if TSUBASAX_WIDGET_EXTENSION
private let widgetIntentLogger = TsubasaXLogging.logger(category: "widget_intents")
#endif

enum OutboundModeAppEnum: String, AppEnum {
    case rule
    case global
    case direct

    static let typeDisplayRepresentation: TypeDisplayRepresentation = "出站模式"

    static let caseDisplayRepresentations: [OutboundModeAppEnum: DisplayRepresentation] = [
        .rule: "规则模式",
        .global: "全局模式",
        .direct: "直连模式",
    ]

    init(outboundMode: OutboundMode) {
        switch outboundMode {
        case .rule: self = .rule
        case .global: self = .global
        case .direct: self = .direct
        }
    }

    var outboundMode: OutboundMode {
        switch self {
        case .rule: return .rule
        case .global: return .global
        case .direct: return .direct
        }
    }
}

struct ToggleTunnelIntent: AppIntent {
    static let title: LocalizedStringResource = "切换代理连接"
    static let description = IntentDescription("在连接与断开状态之间切换 TsubasaX 隧道")
    static let openAppWhenRun = false

    #if TSUBASAX_WIDGET_EXTENSION
    // On iOS, LiveActivityIntent routes perform() to the containing app process in the background
    // so TsubasaXWidgets stays free of Libtsubasax/AppState and networkextension dependencies.
    func perform() async throws -> some IntentResult & ProvidesDialog {
        widgetIntentLogger.warning(
            "event=widget_intent_extension_fallback intent=ToggleTunnelIntent"
        )
        return .result(dialog: "正在切换代理连接")
    }
    #else
    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let state = AppState.shared
        await state.syncTunnelStateForWidgetIntent()
        let shouldDisconnect = state.isTunnelActive
            || state.lifecycleState == .connecting
            || state.lifecycleState == .recovering
        state.recordAppLog(
            level: "info",
            event: "app_intent_executed",
            message: "执行切换代理连接指令",
            context: ["should_disconnect": "\(shouldDisconnect)"]
        )
        if shouldDisconnect {
            await state.disconnect()
            state.syncWidgetSnapshot(forceReload: true)
            return .result(dialog: "已断开代理连接")
        }
        await state.connectAndWaitForWidget(timeoutSeconds: 8)
        state.syncWidgetSnapshot(forceReload: true)
        return .result(dialog: state.isTunnelActive ? "已开启代理连接" : "已发起代理连接")
    }
    #endif
}

@available(iOS 18.0, *)
struct SetTunnelConnectedIntent: SetValueIntent {
    static let title: LocalizedStringResource = "设置代理连接状态"
    static let description = IntentDescription("通过控制中心开启或关闭 TsubasaX 隧道连接")
    static let openAppWhenRun = false

    @Parameter(title: "连接状态")
    var value: Bool

    init() {
        value = false
    }

    init(value: Bool) {
        self.value = value
    }

    #if TSUBASAX_WIDGET_EXTENSION
    // Routed to the containing app process via LiveActivityIntent; kept as a defensive fallback.
    func perform() async throws -> some IntentResult {
        let targetConnected = value
        widgetIntentLogger.warning(
            "event=widget_intent_extension_fallback intent=SetTunnelConnectedIntent connected=\(targetConnected)"
        )
        return .result()
    }
    #else
    @MainActor
    func perform() async throws -> some IntentResult {
        let state = AppState.shared
        await state.syncTunnelStateForWidgetIntent()
        state.recordAppLog(
            level: "info",
            event: "control_center_intent_executed",
            message: value ? "控制中心控件请求连接代理" : "控制中心控件请求断开代理",
            context: ["target_connected": "\(value)"]
        )
        if value {
            if !state.isTunnelActive {
                await state.connectAndWaitForWidget(timeoutSeconds: 8)
            }
        } else {
            await state.disconnect()
        }
        state.syncWidgetSnapshot(forceReload: true)
        return .result()
    }
    #endif
}

struct SwitchOutboundModeIntent: AppIntent {
    static let title: LocalizedStringResource = "切换出站模式"
    static let description = IntentDescription("切换 TsubasaX 路由模式（规则 / 全局 / 直连）")
    static let openAppWhenRun = false

    @Parameter(title: "出站模式")
    var mode: OutboundModeAppEnum

    init() {
        mode = .rule
    }

    init(mode: OutboundModeAppEnum) {
        self.mode = mode
    }

    #if TSUBASAX_WIDGET_EXTENSION
    // Routed to the containing app process via LiveActivityIntent; kept as a defensive fallback.
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let modeValue = mode.rawValue
        widgetIntentLogger.warning(
            "event=widget_intent_extension_fallback intent=SwitchOutboundModeIntent mode=\(modeValue, privacy: .public)"
        )
        return .result(dialog: "正在切换出站模式")
    }
    #else
    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let state = AppState.shared
        await state.syncTunnelStateForWidgetIntent()
        let targetMode = mode.outboundMode
        state.recordAppLog(
            level: "info",
            event: "app_intent_executed",
            message: "执行切换出站模式指令",
            context: ["mode": targetMode.rawValue]
        )
        await state.setOutboundMode(targetMode)
        state.syncWidgetSnapshot(forceReload: true)
        return .result(dialog: "已切换至\(targetMode.clashModeName)模式")
    }
    #endif
}

#if os(iOS)
// LiveActivityIntent instructs iOS 17+ to execute perform() in the containing app process
// in the background without opening foreground UI or adding networkextension to TsubasaXWidgets.
extension ToggleTunnelIntent: LiveActivityIntent {}

@available(iOS 18.0, *)
extension SetTunnelConnectedIntent: LiveActivityIntent {}

extension SwitchOutboundModeIntent: LiveActivityIntent {}
#endif
