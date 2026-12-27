import AppKit
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

@main
struct TsubasaXMacApp: App {
    @NSApplicationDelegateAdaptor(MacAppDelegate.self) private var appDelegate
    @State private var appState = MacAppState()

    var body: some Scene {
        Window("TsubasaX", id: "main") {
            MacRootView(appState: appState, appDelegate: appDelegate)
                .environment(\.locale, appState.effectiveLocale)
                .preferredColorScheme(appState.config.settings.theme.preferredColorScheme)
                .background(
                    MainWindowAccessor { window in
                        appDelegate.attach(appState: appState)
                        appDelegate.registerMainWindow(window)
                    }
                )
                .task {
                    appDelegate.attach(appState: appState)
                    await appState.bootstrapOnLaunch()
                }
        }
        .defaultSize(width: MacLayout.defaultWindowWidth, height: MacLayout.defaultWindowHeight)
        .windowStyle(.hiddenTitleBar)
        .commands {
            MacAppCommands(appState: appState)
        }

        MenuBarExtra {
            MenuBarPopoverView(
                appState: appState,
                telemetry: appState.telemetryStore,
                appDelegate: appDelegate
            )
            .environment(\.locale, appState.effectiveLocale)
            .preferredColorScheme(appState.config.settings.theme.preferredColorScheme)
        } label: {
            MenuBarStatusLabel(
                appState: appState,
                telemetry: appState.telemetryStore
            )
        }
        .menuBarExtraStyle(.window)

        Settings {
            MacSettingsView(appState: appState)
                .environment(\.locale, appState.effectiveLocale)
                .preferredColorScheme(appState.config.settings.theme.preferredColorScheme)
        }
    }
}

private struct MenuBarStatusLabel: View {
    let appState: MacAppState
    let telemetry: MacTelemetryStore

    var body: some View {
        HStack(spacing: 4) {
            MacMenuBarIconView(isActive: appState.isActive)

            if appState.isActive, appState.config.settings.desktopPreferences.showMenuBarSpeed {
                Text(compactSpeed)
                    .font(.system(size: 11, weight: .medium).monospacedDigit())
            }
        }
    }

    private var compactSpeed: String {
        let rate = telemetry.downloadRate
        if rate < 1000 {
            return "0 KB/s"
        }
        return DesktopByteFormat.rate(rate)
    }
}

private struct MacAppCommands: Commands {
    let appState: MacAppState

    var body: some Commands {
        CommandMenu("代理") {
            Button(appState.isActive ? "停止代理" : "启动代理") {
                Task { await appState.toggleProxy() }
            }
            .keyboardShortcut("k", modifiers: .command)

            Divider()

            Button("刷新订阅") {
                Task { await appState.refreshAllSubscriptions() }
            }
            .keyboardShortcut("r", modifiers: .command)

            Button("全部节点测速") {
                Task { await appState.testAllNodesDelay() }
            }
            .keyboardShortcut("t", modifiers: [.command, .shift])

            Button("复制终端代理命令") {
                appState.copyShellExportCommand()
            }
            .keyboardShortcut("c", modifiers: [.command, .shift])

            Divider()

            Button("修复网络") {
                Task { await appState.repairNetwork() }
            }
            .keyboardShortcut("f", modifiers: [.command, .shift])
        }

        CommandMenu("导航") {
            Button("概览") { appState.activeTab = .overview }
                .keyboardShortcut("1", modifiers: .command)
            Button("策略") { appState.activeTab = .policies }
                .keyboardShortcut("2", modifiers: .command)
            Button("设备") { appState.activeTab = .machines }
                .keyboardShortcut("3", modifiers: .command)
            Button("规则") { appState.activeTab = .rules }
                .keyboardShortcut("4", modifiers: .command)
            Button("连接") { appState.activeTab = .connections }
                .keyboardShortcut("5", modifiers: .command)
            Button("日志") { appState.activeTab = .logs }
                .keyboardShortcut("6", modifiers: .command)

            Divider()

            Button("显示或隐藏侧边栏") {
                NotificationCenter.default.post(name: .toggleMacSidebar, object: nil)
            }
            .keyboardShortcut("s", modifiers: [.command, .option])
        }
    }
}
