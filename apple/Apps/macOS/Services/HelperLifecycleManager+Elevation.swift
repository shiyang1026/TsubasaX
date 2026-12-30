import Foundation
import ServiceManagement
import TsubasaXDesktopCore
import TsubasaXShared

extension HelperLifecycleManager {
    func installOrUpdatePrivilegedDaemonUnlocked(
        stopRunningDaemonCore: Bool
    ) async throws -> HelperConnection {
        try Task.checkCancellation()
        try verifyBundledBinariesPresent()

        let identity = MacPrivilegedDaemonPlanner.detectCurrentAppIdentity()
        let peerPolicy: MacDaemonPeerPolicy
        do {
            peerPolicy = try MacPrivilegedDaemonPlanner.resolvePeerPolicy(for: identity)
        } catch let planError as MacPrivilegedDaemonPlanError {
            if case let .appMustBeInApplications(path) = planError {
                throw HelperLifecycleError.appMustBeInApplications(path)
            }
            throw HelperLifecycleError.daemonInstallFailed(planError.localizedDescription)
        }

        let plistData: Data
        do {
            plistData = try MacPrivilegedDaemonPlanner.buildLaunchDaemonPlistData(peerPolicy: peerPolicy)
        } catch {
            throw HelperLifecycleError.daemonInstallFailed(error.localizedDescription)
        }

        if stopRunningDaemonCore, currentMode == .privilegedDaemon, let client = activeClient {
            _ = try? await client.stopCore()
            await client.disconnect()
            activeClient = nil
        }

        await unregisterLegacySMAppServiceDaemonIfNeeded()
        paths.ensureDirectoriesExist()

        let bundledHelperPath = paths.bundledHelperURL.path
        let bundledCorePath = paths.bundledCoreURL.path
        let runtimeDir = paths.runtimeDirectory

        try await Task.detached(priority: .userInitiated) {
            let fm = FileManager.default
            let stagedPlistURL = runtimeDir
                .appendingPathComponent("tsubasax-daemon-\(UUID().uuidString).plist")
            try plistData.write(to: stagedPlistURL, options: .atomic)
            try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: stagedPlistURL.path)
            defer { try? fm.removeItem(at: stagedPlistURL) }

            let script = MacPrivilegedDaemonScripts.buildInstallScript(
                bundledHelperPath: bundledHelperPath,
                bundledCorePath: bundledCorePath,
                stagedPlistPath: stagedPlistURL.path
            )
            try Self.runElevatedBashScript(
                script: script,
                runtimeDirectory: runtimeDir,
                prompt: "TsubasaX 需要管理员权限以安装或更新系统后台网络服务（用于 TUN 增强模式与 FakeTCP 原始套接字）。",
                isUninstall: false
            )
        }.value

        // Stop any user-mode helper only after privileged installation succeeds so cancelling
        // the authorization dialog leaves an active System Proxy session uninterrupted.
        await stopUserModeCoreAndProcess()

        let (client, ack) = try await connectDaemonWithRetry(attempts: 25)
        await replaceActiveClient(client, mode: .privilegedDaemon)
        return HelperConnection(client: client, mode: .privilegedDaemon, handshake: ack)
    }

    func unregisterLegacySMAppServiceDaemonIfNeeded() async {
        let legacy = SMAppService.daemon(plistName: MacPrivilegedDaemonConstants.plistFileName)
        if legacy.status != .notRegistered {
            try? await legacy.unregister()
        }
    }

    func stopActiveOrLiveDaemonCoreForRemoval() async {
        if let client = activeClient {
            _ = try? await client.stopCore()
            _ = try? await client.recoverNetwork(force: true)
            await client.disconnect()
            activeClient = nil
            return
        }
        let probe = TsubasaXIPCClient(
            socketPath: MacPrivilegedDaemonConstants.socketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.probeTimeoutSeconds
        )
        if await (try? probe.connectAndHandshake()) != nil {
            _ = try? await probe.stopCore()
            _ = try? await probe.recoverNetwork(force: true)
        }
        await probe.disconnect()
    }

    nonisolated static func runElevatedBashScript(
        script: String,
        runtimeDirectory: URL,
        prompt: String,
        isUninstall: Bool
    ) throws {
        let fm = FileManager.default
        try fm.createDirectory(at: runtimeDirectory, withIntermediateDirectories: true)
        let scriptURL = runtimeDirectory.appendingPathComponent("tsubasax-daemon-\(UUID().uuidString).sh")
        try Data(script.utf8).write(to: scriptURL, options: .atomic)
        try fm.setAttributes([.posixPermissions: NSNumber(value: 0o600)], ofItemAtPath: scriptURL.path)
        defer { try? fm.removeItem(at: scriptURL) }

        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = [
            "-e", "on run argv",
            "-e", "do shell script \"/bin/bash \" & quoted form of (item 1 of argv) "
                + "with prompt (item 2 of argv) with administrator privileges",
            "-e", "end run",
            "--",
            scriptURL.path,
            prompt,
        ]
        let stderrPipe = Pipe()
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = stderrPipe
        do {
            try proc.run()
        } catch {
            if isUninstall {
                throw HelperLifecycleError.daemonUninstallFailed(error.localizedDescription)
            }
            throw HelperLifecycleError.daemonInstallFailed(error.localizedDescription)
        }
        let stderrData = stderrPipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()

        guard proc.terminationStatus == 0 else {
            let stderrText = String(data: stderrData, encoding: .utf8) ?? ""
            let failure = MacPrivilegedDaemonPlanner.classifyAuthorizationFailure(
                exitCode: proc.terminationStatus,
                stderr: stderrText
            )
            switch failure {
            case .cancelled:
                throw HelperLifecycleError.authorizationCancelled
            case let .failed(reason):
                let safeReason = TsubasaXLogging.redactText(reason)
                if isUninstall {
                    throw HelperLifecycleError.daemonUninstallFailed(safeReason)
                }
                throw HelperLifecycleError.daemonInstallFailed(safeReason)
            }
        }
    }
}
