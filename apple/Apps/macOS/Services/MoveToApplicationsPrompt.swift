import AppKit
import Foundation
import TsubasaXDesktopCore

@MainActor
enum MoveToApplicationsPrompt {
    private static let suppressKey = "tsubasax.macos.suppressMoveToApplicationsAlert"

    static func checkAndPromptIfNeeded() {
        guard !UserDefaults.standard.bool(forKey: suppressKey) else { return }
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app",
              MacAppPathValidator.shouldPromptMoveToApplications(bundlePath: bundleURL.path)
        else {
            return
        }

        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "移至「应用程序」文件夹？"
        alert.informativeText = "从当前位置运行会影响开机启动、后台服务及自动更新。"
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = "不再提醒"
        alert.addButton(withTitle: "移动并重新打开")
        alert.addButton(withTitle: "暂不移动")

        let response = alert.runModal()
        if alert.suppressionButton?.state == .on {
            UserDefaults.standard.set(true, forKey: suppressKey)
        }
        guard response == .alertFirstButtonReturn else { return }
        Task {
            await performMoveAndRelaunch(from: bundleURL)
        }
    }

    static func promptAndMoveNow() {
        let bundleURL = Bundle.main.bundleURL
        guard bundleURL.pathExtension == "app" else {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "请从「应用程序」文件夹运行"
            alert.informativeText = "请将打包后的 TsubasaX.app 放入 /Applications 目录后再启用系统特权服务。"
            alert.addButton(withTitle: "好")
            alert.runModal()
            return
        }
        Task {
            await performMoveAndRelaunch(from: bundleURL)
        }
    }

    private static func performMoveAndRelaunch(from sourceURL: URL) async {
        let applicationsDir = URL(fileURLWithPath: "/Applications", isDirectory: true)
        let targetURL = applicationsDir.appendingPathComponent(sourceURL.lastPathComponent)

        do {
            try await Task.detached(priority: .userInitiated) {
                try copyAndReplaceAtomically(sourceURL: sourceURL, targetURL: targetURL)
                stripQuarantineAttributeSync(at: targetURL)
            }.value

            let config = NSWorkspace.OpenConfiguration()
            config.createsNewApplicationInstance = true
            NSWorkspace.shared.openApplication(at: targetURL, configuration: config) { _, _ in
                Task { @MainActor in
                    NSApp.terminate(nil)
                }
            }
        } catch {
            let errAlert = NSAlert()
            errAlert.alertStyle = .warning
            errAlert.messageText = "无法自动移动应用"
            errAlert.informativeText = "请手动将 TsubasaX.app 拖入「应用程序」文件夹后再打开。\n\(error.localizedDescription)"
            errAlert.addButton(withTitle: "好")
            errAlert.runModal()
        }
    }

    // Stage a writable copy inside /Applications before replaceItemAt so upgrading from
    // a read-only DMG (/Volumes/...) or AppTranslocation volume never fails with EROFS.
    private nonisolated static func copyAndReplaceAtomically(sourceURL: URL, targetURL: URL) throws {
        let fm = FileManager.default
        let stagingURL = targetURL.deletingLastPathComponent()
            .appendingPathComponent(".\(targetURL.lastPathComponent).staging.\(UUID().uuidString)")
        defer { try? fm.removeItem(at: stagingURL) }

        try fm.copyItem(at: sourceURL, to: stagingURL)
        if fm.fileExists(atPath: targetURL.path) {
            _ = try fm.replaceItemAt(
                targetURL,
                withItemAt: stagingURL,
                backupItemName: nil,
                options: []
            )
        } else {
            try fm.moveItem(at: stagingURL, to: targetURL)
        }
    }

    private nonisolated static func stripQuarantineAttributeSync(at appURL: URL) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/xattr")
        proc.arguments = ["-dr", "com.apple.quarantine", appURL.path]
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        try? proc.run()
        proc.waitUntilExit()
    }
}
