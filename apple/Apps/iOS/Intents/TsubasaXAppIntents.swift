import AppIntents
import Foundation
import TsubasaXShared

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
        state.syncWidgetSnapshot(forceReload: true)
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
        state.syncWidgetSnapshot(forceReload: true)
        return .result(dialog: "已断开代理连接")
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
