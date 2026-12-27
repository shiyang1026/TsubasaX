import AppIntents
import Foundation
import TsubasaXShared

enum OutboundModeAppEnum: String, AppEnum {
    case rule
    case global
    case direct

    static var typeDisplayRepresentation: TypeDisplayRepresentation {
        "出站模式"
    }

    static var caseDisplayRepresentations: [OutboundModeAppEnum: DisplayRepresentation] {
        [
            .rule: "规则模式",
            .global: "全局模式",
            .direct: "直连模式",
        ]
    }

    var outboundMode: OutboundMode {
        switch self {
        case .rule: return .rule
        case .global: return .global
        case .direct: return .direct
        }
    }
}

struct ConnectTunnelIntent: AppIntent {
    static let title: LocalizedStringResource = "连接代理"
    static let description = IntentDescription("启动 TsubasaX 隧道连接")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let state = AppState.shared
        await state.bootstrapIfNeeded()
        state.recordAppLog(level: "info", event: "app_intent_executed", message: "执行快捷指令：连接代理")
        if !state.isTunnelActive {
            await state.connect()
        }
        state.syncWidgetSnapshot()
        return .result(dialog: state.isTunnelActive ? "已发起代理连接" : "无法连接，请先检查节点或组网配置")
    }
}

struct DisconnectTunnelIntent: AppIntent {
    static let title: LocalizedStringResource = "断开代理"
    static let description = IntentDescription("断开 TsubasaX 隧道连接")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let state = AppState.shared
        await state.bootstrapIfNeeded()
        state.recordAppLog(level: "info", event: "app_intent_executed", message: "执行快捷指令：断开代理")
        await state.disconnect()
        state.syncWidgetSnapshot()
        return .result(dialog: "已断开代理连接")
    }
}

struct ToggleTunnelIntent: AppIntent {
    static let title: LocalizedStringResource = "切换代理连接"
    static let description = IntentDescription("在连接与断开状态之间切换 TsubasaX 隧道")
    static let openAppWhenRun = false

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let state = AppState.shared
        await state.bootstrapIfNeeded()
        let wasActive = state.isTunnelActive
        state.recordAppLog(
            level: "info",
            event: "app_intent_executed",
            message: "执行快捷指令：切换代理连接",
            context: ["was_active": "\(wasActive)"]
        )
        if wasActive {
            await state.disconnect()
            state.syncWidgetSnapshot()
            return .result(dialog: "已断开代理连接")
        }
        await state.connect()
        state.syncWidgetSnapshot()
        return .result(dialog: "已发起代理连接")
    }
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

    @MainActor
    func perform() async throws -> some IntentResult & ProvidesDialog {
        let state = AppState.shared
        await state.bootstrapIfNeeded()
        let targetMode = mode.outboundMode
        state.recordAppLog(
            level: "info",
            event: "app_intent_executed",
            message: "执行快捷指令：切换出站模式",
            context: ["mode": targetMode.rawValue]
        )
        await state.setOutboundMode(targetMode)
        return .result(dialog: "已切换至\(targetMode.clashModeName)模式")
    }
}

struct TsubasaXAppShortcutsProvider: AppShortcutsProvider {
    static var appShortcuts: [AppShortcut] {
        AppShortcut(
            intent: ConnectTunnelIntent(),
            phrases: ["用 \(.applicationName) 连接代理", "Connect \(.applicationName)"],
            shortTitle: "连接代理",
            systemImageName: "bolt.shield"
        )
        AppShortcut(
            intent: DisconnectTunnelIntent(),
            phrases: ["断开 \(.applicationName) 代理", "Disconnect \(.applicationName)"],
            shortTitle: "断开代理",
            systemImageName: "bolt.slash"
        )
        AppShortcut(
            intent: ToggleTunnelIntent(),
            phrases: ["切换 \(.applicationName) 连接", "Toggle \(.applicationName)"],
            shortTitle: "切换连接",
            systemImageName: "arrow.triangle.2.circlepath"
        )
        AppShortcut(
            intent: SwitchOutboundModeIntent(),
            phrases: ["切换 \(.applicationName) 出站模式", "Switch \(.applicationName) Mode"],
            shortTitle: "切换模式",
            systemImageName: "point.topleft.down.curvedto.point.bottomright.up"
        )
    }
}
