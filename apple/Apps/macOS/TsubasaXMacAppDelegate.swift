import AppKit
import Foundation
import TsubasaXDesktopCore

@MainActor
final class MacAppDelegate: NSObject, NSApplicationDelegate {
    private static let mainWindowAutosaveName = "TsubasaXMainWindow"

    weak var appState: MacAppState?
    let trafficLights = TrafficLightPositioner()
    private weak var mainWindow: NSWindow?
    private var workspaceObservers: [NSObjectProtocol] = []
    private var windowObservers: [NSObjectProtocol] = []
    private var isTerminatingCleanly = false
    private var hasShownMainWindow = false
    private var pendingHideAfterFullScreenExit = false

    func attach(appState: MacAppState) {
        self.appState = appState
        installWorkspaceObservers()
    }

    // The SwiftUI-owned window delegate stays untouched; close and ⌘W (performClose routes through the
    // close button action) are redirected to hide the window so the proxy keeps running.
    func registerMainWindow(_ window: NSWindow) {
        guard mainWindow !== window else { return }
        mainWindow = window
        window.titlebarSeparatorStyle = .none
        let hasSavedFrame = UserDefaults.standard.string(
            forKey: "NSWindow Frame \(Self.mainWindowAutosaveName)"
        ) != nil
        interceptCloseButton(of: window)
        trafficLights.attach(to: window)
        DispatchQueue.main.async { [weak self, weak window] in
            guard let self, let window else { return }
            applyInitialFrame(to: window, hasSavedFrame: hasSavedFrame)
            updateMainWindowVisibility(window)
        }
        installWindowObservers(for: window)
        updateMainWindowVisibility(window)
    }

    @discardableResult
    func showMainWindow() -> Bool {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
        guard let window = mainWindow else { return false }
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        window.makeKeyAndOrderFront(nil)
        hasShownMainWindow = true
        updateMainWindowVisibility(window)
        return true
    }

    func prepareForSettingsPresentation() {
        if NSApp.activationPolicy() != .regular {
            NSApp.setActivationPolicy(.regular)
        }
        NSApp.activate(ignoringOtherApps: true)
    }

    @objc func hideMainWindow(_: Any?) {
        guard let window = mainWindow else { return }
        if window.styleMask.contains(.fullScreen) {
            pendingHideAfterFullScreenExit = true
            window.toggleFullScreen(nil)
            return
        }
        performHide(of: window)
    }

    func applicationDidFinishLaunching(_: Notification) {
        Task { @MainActor in
            MoveToApplicationsPrompt.checkAndPromptIfNeeded()
        }
    }

    func applicationShouldHandleReopen(_: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func application(_: NSApplication, open urls: [URL]) {
        guard let appState else { return }
        showMainWindow()
        Task { @MainActor in
            for url in urls {
                await appState.handleIncomingURL(url)
            }
        }
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard !isTerminatingCleanly, let appState else {
            return .terminateNow
        }
        if appState.isActive, appState.config.settings.desktopPreferences.confirmQuitWhenActive {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "代理正在运行，确认退出 TsubasaX？"
            alert.informativeText = "退出前将自动停止核心并恢复系统代理设置。"
            alert.addButton(withTitle: "停止并退出")
            alert.addButton(withTitle: "取消")
            if alert.runModal() != .alertFirstButtonReturn {
                return .terminateCancel
            }
        }

        isTerminatingCleanly = true
        Task { @MainActor in
            await appState.shutdownForQuit()
            sender.reply(toApplicationShouldTerminate: true)
        }
        return .terminateLater
    }

    private func performHide(of window: NSWindow) {
        window.orderOut(nil)
        appState?.isMainWindowVisible = false
        applyDockPolicyIfNoWindowsVisible(excluding: window)
    }

    // A window that launches already filling the screen has no smaller "user frame", so the title bar
    // double-click zoom has nothing to restore to. Launch at the layout's default size instead, and
    // re-enter the zoomed state on top of it when the previous session quit while zoomed.
    private func applyInitialFrame(to window: NSWindow, hasSavedFrame: Bool) {
        guard let visible = (window.screen ?? NSScreen.main)?.visibleFrame else { return }
        if hasSavedFrame {
            window.setFrameUsingName(Self.mainWindowAutosaveName)
        }
        let fillsScreen = abs(window.frame.width - visible.width) < 24
            && abs(window.frame.height - visible.height) < 24
        if !hasSavedFrame || fillsScreen {
            let size = NSSize(
                width: min(MacLayout.defaultWindowWidth, (visible.width * 0.9).rounded()),
                height: min(MacLayout.defaultWindowHeight, (visible.height * 0.9).rounded())
            )
            let origin = NSPoint(
                x: (visible.midX - size.width / 2).rounded(),
                y: (visible.midY - size.height / 2).rounded()
            )
            window.setFrame(NSRect(origin: origin, size: size), display: true)
            if hasSavedFrame, fillsScreen {
                window.zoom(nil)
            }
        }
        window.setFrameAutosaveName(Self.mainWindowAutosaveName)
    }

    private func interceptCloseButton(of window: NSWindow) {
        guard let close = window.standardWindowButton(.closeButton) else { return }
        if close.target !== self || close.action != #selector(hideMainWindow(_:)) {
            close.target = self
            close.action = #selector(hideMainWindow(_:))
        }
    }

    @objc private func handleWindowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing.styleMask.contains(.titled) else { return }
        applyDockPolicyIfNoWindowsVisible(excluding: closing)
    }

    private func applyDockPolicyIfNoWindowsVisible(excluding closing: NSWindow?) {
        guard hasShownMainWindow,
              appState?.config.settings.desktopPreferences.hideDockOnWindowClose == true
        else { return }
        if let main = mainWindow, main !== closing, main.isVisible {
            return
        }
        let hasOtherTitledWindow = NSApp.windows.contains { window in
            window !== closing && window !== mainWindow && window.isVisible && window.styleMask.contains(.titled)
        }
        if !hasOtherTitledWindow {
            NSApp.setActivationPolicy(.accessory)
        }
    }

    private func installWorkspaceObservers() {
        guard workspaceObservers.isEmpty else { return }
        let wsCenter = NSWorkspace.shared.notificationCenter
        let sleepObs = wsCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.appState?.handleSystemWillSleep()
            }
        }
        let wakeObs = wsCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.appState?.handleSystemDidWake()
            }
        }
        workspaceObservers = [sleepObs, wakeObs]
    }

    private func installWindowObservers(for window: NSWindow) {
        let nc = NotificationCenter.default
        for observer in windowObservers {
            nc.removeObserver(observer)
        }
        windowObservers.removeAll()
        nc.removeObserver(self, name: NSWindow.willCloseNotification, object: nil)

        let visibilityEvents: [Notification.Name] = [
            NSWindow.didChangeOcclusionStateNotification,
            NSWindow.didDeminiaturizeNotification,
        ]
        for name in visibilityEvents {
            windowObservers.append(nc.addObserver(
                forName: name,
                object: window,
                queue: .main
            ) { [weak self, weak window] _ in
                Task { @MainActor [weak self, weak window] in
                    guard let window else { return }
                    self?.updateMainWindowVisibility(window)
                }
            })
        }
        windowObservers.append(nc.addObserver(
            forName: NSWindow.didMiniaturizeNotification,
            object: window,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.appState?.isMainWindowVisible = false
            }
        })
        windowObservers.append(nc.addObserver(
            forName: NSWindow.didBecomeKeyNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            Task { @MainActor [weak self, weak window] in
                guard let self, let window else { return }
                hasShownMainWindow = true
                interceptCloseButton(of: window)
                updateMainWindowVisibility(window)
            }
        })
        windowObservers.append(nc.addObserver(
            forName: NSWindow.didExitFullScreenNotification,
            object: window,
            queue: .main
        ) { [weak self, weak window] _ in
            Task { @MainActor [weak self, weak window] in
                guard let self, let window, pendingHideAfterFullScreenExit else { return }
                pendingHideAfterFullScreenExit = false
                performHide(of: window)
            }
        })
        nc.addObserver(
            self,
            selector: #selector(handleWindowWillClose(_:)),
            name: NSWindow.willCloseNotification,
            object: nil
        )
    }

    private func updateMainWindowVisibility(_ window: NSWindow) {
        if window.isVisible {
            hasShownMainWindow = true
        }
        let visible = window.isVisible
            && !window.isMiniaturized
            && window.occlusionState.contains(.visible)
        appState?.isMainWindowVisible = visible
    }
}
