import AppKit
import Foundation
import ServiceManagement
import TsubasaXDesktopCore
import TsubasaXShared

@MainActor
final class HelperLifecycleManager {
    static let activeTimeoutSeconds = 35
    static let probeTimeoutSeconds = 3

    let paths: MacAppPaths
    let appVersion: String
    var userHelperProcess: Process?
    var activeClient: TsubasaXIPCClient?
    private var lifecycleLockBusy = false
    private var lifecycleWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var currentMode: HelperRunMode = .userMode

    init(paths: MacAppPaths) {
        self.paths = paths
        appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }

    var loginItemService: SMAppService {
        SMAppService.mainApp
    }

    func queryDaemonState() -> HelperDaemonState {
        let fm = FileManager.default
        let hasBundledHelper = fm.isExecutableFile(atPath: paths.bundledHelperURL.path)
        let hasBundledCore = fm.isExecutableFile(atPath: paths.bundledCoreURL.path)
        guard hasBundledHelper, hasBundledCore else {
            return .unavailable
        }

        let identity = MacPrivilegedDaemonPlanner.detectCurrentAppIdentity()
        let expectedArgs = (try? MacPrivilegedDaemonPlanner.resolvePeerPolicy(for: identity))
            .map(MacPrivilegedDaemonPlanner.buildProgramArguments(peerPolicy:))

        let status = MacPrivilegedDaemonStatusInspector.inspect(
            bundledHelperPath: paths.bundledHelperURL.path,
            bundledCorePath: paths.bundledCoreURL.path,
            expectedProgramArguments: expectedArgs
        )
        switch status {
        case .notInstalled:
            return .notInstalled
        case .installed:
            return .installed
        case .needsUpdate:
            return .needsUpdate
        }
    }

    func isLaunchAtLoginEnabled() -> Bool {
        loginItemService.status == .enabled
    }

    func setLaunchAtLogin(_ enabled: Bool) throws {
        if enabled {
            try loginItemService.register()
        } else {
            try loginItemService.unregister()
        }
    }

    func currentActiveClient() -> TsubasaXIPCClient? {
        activeClient
    }

    func ensureClient(preferPrivileged: Bool) async throws -> HelperConnection {
        try await withSerializedLifecycle {
            try await ensureClientUnlocked(preferPrivileged: preferPrivileged)
        }
    }

    func installOrUpdatePrivilegedDaemon(
        stopRunningDaemonCore: Bool = true
    ) async throws -> HelperConnection {
        try await withSerializedLifecycle {
            try await installOrUpdatePrivilegedDaemonUnlocked(
                stopRunningDaemonCore: stopRunningDaemonCore
            )
        }
    }

    // Probes with a short-timeout client without poisoning `activeClient`, then upgrades to a
    // full-timeout client (35s) once a live helper is confirmed.
    func probeExistingHelperIfAvailable() async -> HelperConnection? {
        if let existing = activeClient,
           let ack = try? await existing.connectAndHandshake()
        {
            return HelperConnection(client: existing, mode: currentMode, handshake: ack)
        }
        let state = queryDaemonState()
        if state == .installed || state == .needsUpdate, let daemonConn = await probeAndUpgradeClient(
            socketPath: MacPrivilegedDaemonConstants.socketPath,
            mode: .privilegedDaemon
        ) {
            return daemonConn
        }
        return await probeAndUpgradeClient(
            socketPath: paths.userHelperSocketPath,
            mode: .userMode
        )
    }

    func checkDaemonVersionMismatch(handshake: HandshakeAck) -> Bool {
        guard currentMode == .privilegedDaemon else { return false }
        if queryDaemonState() == .needsUpdate {
            return true
        }
        guard appVersion != "dev" else { return false }
        return handshake.helperVersion != appVersion
    }

    func removePrivilegedService() async throws {
        try await withSerializedLifecycle {
            await stopActiveOrLiveDaemonCoreForRemoval()
            if MacPrivilegedDaemonStatusInspector.hasAnySystemArtifacts() {
                let script = MacPrivilegedDaemonScripts.buildUninstallScript()
                let runtimeDir = paths.runtimeDirectory
                try await Task.detached(priority: .userInitiated) {
                    try Self.runElevatedBashScript(
                        script: script,
                        runtimeDirectory: runtimeDir,
                        prompt: "TsubasaX 需要管理员权限以彻底移除系统后台服务与相关文件。",
                        isUninstall: true
                    )
                }.value
            }
            await unregisterLegacySMAppServiceDaemonIfNeeded()
            if isLaunchAtLoginEnabled() {
                try? await loginItemService.unregister()
            }
            await stopUserModeHelperProcessAsync()
            currentMode = .userMode
        }
    }

    func shutdownForAppTermination() async {
        if let client = activeClient {
            _ = try? await client.stopCore(gracefulTimeoutMS: 3000)
            await client.disconnect()
            activeClient = nil
        }
        await stopUserModeHelperProcessAsync()
    }

    func disconnectClientOnly() async {
        if let client = activeClient {
            await client.disconnect()
            activeClient = nil
        }
    }
}

extension HelperLifecycleManager {
    private func withSerializedLifecycle<T>(_ operation: () async throws -> T) async throws -> T {
        while lifecycleLockBusy {
            await withCheckedContinuation { continuation in
                lifecycleWaiters.append(continuation)
            }
        }
        lifecycleLockBusy = true
        defer {
            lifecycleLockBusy = false
            if !lifecycleWaiters.isEmpty {
                let next = lifecycleWaiters.removeFirst()
                next.resume()
            }
        }
        try Task.checkCancellation()
        return try await operation()
    }

    func replaceActiveClient(_ newClient: TsubasaXIPCClient, mode: HelperRunMode) async {
        if let existing = activeClient, existing !== newClient {
            await existing.disconnect()
        }
        activeClient = newClient
        currentMode = mode
    }

    private func probeAndUpgradeClient(
        socketPath: String,
        mode: HelperRunMode
    ) async -> HelperConnection? {
        let probe = TsubasaXIPCClient(
            socketPath: socketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.probeTimeoutSeconds
        )
        guard await (try? probe.connectAndHandshake()) != nil else {
            await probe.disconnect()
            return nil
        }
        await probe.disconnect()

        let fullClient = TsubasaXIPCClient(
            socketPath: socketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.activeTimeoutSeconds
        )
        guard let ack = try? await fullClient.connectAndHandshake() else {
            await fullClient.disconnect()
            return nil
        }
        await replaceActiveClient(fullClient, mode: mode)
        return HelperConnection(client: fullClient, mode: mode, handshake: ack)
    }

    private func ensureClientUnlocked(preferPrivileged: Bool) async throws -> HelperConnection {
        let daemonStatus = queryDaemonState()

        if preferPrivileged {
            if daemonStatus == .unavailable {
                try verifyBundledBinariesPresent()
            }
            if daemonStatus == .installed {
                if let reused = await reuseOrConnectInstalledDaemon(attempts: 8) {
                    return reused
                }
            }
            return try await installOrUpdatePrivilegedDaemonUnlocked(stopRunningDaemonCore: false)
        }

        if daemonStatus == .installed,
           let reused = await reuseOrConnectInstalledDaemon(attempts: 3)
        {
            return reused
        }

        if let existing = activeClient, currentMode == .userMode {
            do {
                let ack = try await existing.connectAndHandshake()
                return HelperConnection(client: existing, mode: .userMode, handshake: ack)
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                await existing.disconnect()
                activeClient = nil
            }
        }
        return try await launchAndConnectUserModeHelper()
    }

    private func reuseOrConnectInstalledDaemon(attempts: Int) async -> HelperConnection? {
        if let existing = activeClient, currentMode == .privilegedDaemon {
            if let ack = try? await existing.connectAndHandshake() {
                return HelperConnection(client: existing, mode: .privilegedDaemon, handshake: ack)
            }
            await existing.disconnect()
            activeClient = nil
        }
        guard let (client, ack) = try? await connectDaemonWithRetry(attempts: attempts) else {
            return nil
        }
        await stopUserModeCoreAndProcess()
        await replaceActiveClient(client, mode: .privilegedDaemon)
        return HelperConnection(client: client, mode: .privilegedDaemon, handshake: ack)
    }

    func verifyBundledBinariesPresent() throws {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: paths.bundledHelperURL.path) else {
            throw HelperLifecycleError.bundledBinaryMissing("tsubasax-helper")
        }
        guard fm.isExecutableFile(atPath: paths.bundledCoreURL.path) else {
            throw HelperLifecycleError.bundledBinaryMissing("tsubasax-core")
        }
    }

    private func launchAndConnectUserModeHelper() async throws -> HelperConnection {
        try verifyBundledBinariesPresent()
        paths.ensureDirectoriesExist()

        let existingClient = TsubasaXIPCClient(
            socketPath: paths.userHelperSocketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.activeTimeoutSeconds
        )
        if let ack = try? await existingClient.connectAndHandshake() {
            await replaceActiveClient(existingClient, mode: .userMode)
            return HelperConnection(client: existingClient, mode: .userMode, handshake: ack)
        }
        await existingClient.disconnect()

        await stopUserModeHelperProcessAsync()
        let proc = Process()
        proc.executableURL = paths.bundledHelperURL
        proc.arguments = [
            "--endpoint", paths.userHelperSocketPath,
            "--core-binary", paths.bundledCoreURL.path,
            "--state-dir", paths.userHelperStateDirectory.path,
            "--allowed-root", paths.appSupportRoot.path,
            "--allowed-root", paths.cachesRoot.path,
            "--ui-crash-policy", MacPrivilegedDaemonConstants.uiCrashPolicy,
            "--log-format", "json",
            "--log-level", "warn",
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            throw HelperLifecycleError.userHelperLaunchFailed(error.localizedDescription)
        }
        userHelperProcess = proc

        let client = TsubasaXIPCClient(
            socketPath: paths.userHelperSocketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.activeTimeoutSeconds
        )
        var lastError: String?
        for _ in 0..<25 {
            try Task.checkCancellation()
            if !proc.isRunning {
                throw HelperLifecycleError.userHelperLaunchFailed("辅助进程提前退出（退出码 \(proc.terminationStatus)）")
            }
            do {
                let ack = try await client.connectAndHandshake()
                await replaceActiveClient(client, mode: .userMode)
                return HelperConnection(client: client, mode: .userMode, handshake: ack)
            } catch is CancellationError {
                await client.disconnect()
                throw CancellationError()
            } catch {
                lastError = error.localizedDescription
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        await client.disconnect()
        throw HelperLifecycleError.daemonTimeout(lastError)
    }

    func connectDaemonWithRetry(attempts: Int) async throws -> (TsubasaXIPCClient, HandshakeAck) {
        let probe = TsubasaXIPCClient(
            socketPath: MacPrivilegedDaemonConstants.socketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.probeTimeoutSeconds
        )
        var lastError: String?
        for _ in 0..<attempts {
            try Task.checkCancellation()
            do {
                _ = try await probe.connectAndHandshake()
                await probe.disconnect()
                let fullClient = TsubasaXIPCClient(
                    socketPath: MacPrivilegedDaemonConstants.socketPath,
                    clientVersion: appVersion,
                    ioTimeoutSeconds: Self.activeTimeoutSeconds
                )
                let ack = try await fullClient.connectAndHandshake()
                return (fullClient, ack)
            } catch is CancellationError {
                await probe.disconnect()
                throw CancellationError()
            } catch {
                lastError = error.localizedDescription
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        await probe.disconnect()
        throw HelperLifecycleError.daemonTimeout(lastError)
    }

    func stopUserModeCoreAndProcess() async {
        if currentMode == .userMode, let client = activeClient {
            _ = try? await client.stopCore(gracefulTimeoutMS: 3000)
            await client.disconnect()
            activeClient = nil
        }
        await stopUserModeHelperProcessAsync()
    }

    func stopUserModeHelperProcessAsync() async {
        guard let proc = userHelperProcess else { return }
        userHelperProcess = nil
        guard proc.isRunning else { return }

        proc.terminate()
        let deadline = Date().addingTimeInterval(3.0)
        while proc.isRunning, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
        if proc.isRunning {
            kill(proc.processIdentifier, SIGKILL)
        }
    }
}
