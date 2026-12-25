import AppKit
import Foundation
import ServiceManagement
import TsubasaXDesktopCore

@MainActor
final class HelperLifecycleManager {
    static let daemonPlistName = "io.github.shiyang1026.tsubasax.helper.plist"
    private static let activeTimeoutSeconds = 35
    private static let probeTimeoutSeconds = 3

    private let paths: MacAppPaths
    private let appVersion: String
    private var userHelperProcess: Process?
    private var activeClient: TsubasaXIPCClient?
    private var lifecycleLockBusy = false
    private var lifecycleWaiters: [CheckedContinuation<Void, Never>] = []
    private(set) var currentMode: HelperRunMode = .userMode

    init(paths: MacAppPaths) {
        self.paths = paths
        appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
    }

    var daemonService: SMAppService {
        SMAppService.daemon(plistName: Self.daemonPlistName)
    }

    var loginItemService: SMAppService {
        SMAppService.mainApp
    }

    func queryDaemonState() -> HelperDaemonState {
        switch daemonService.status {
        case .enabled:
            return .enabled
        case .requiresApproval:
            return .requiresApproval
        case .notFound:
            return .notFound
        case .notRegistered:
            return .notRegistered
        @unknown default:
            return .notRegistered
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

    func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    func currentActiveClient() -> TsubasaXIPCClient? {
        activeClient
    }

    func ensureClient(preferPrivileged: Bool) async throws -> HelperConnection {
        try await withSerializedLifecycle {
            try await ensureClientUnlocked(preferPrivileged: preferPrivileged)
        }
    }

    func registerAndConnectPrivilegedDaemon(
        retryTransientRegistration: Bool = false
    ) async throws -> HelperConnection {
        try await withSerializedLifecycle {
            try await registerAndConnectPrivilegedDaemonUnlocked(
                retryTransientRegistration: retryTransientRegistration
            )
        }
    }

    func waitForDaemonApprovalAndConnect(maxWaitSeconds: Int = 60) async throws -> HelperConnection {
        for _ in 0..<maxWaitSeconds {
            try Task.checkCancellation()
            if queryDaemonState() == .enabled {
                return try await withSerializedLifecycle {
                    await stopUserModeCoreAndProcess()
                    let (client, ack) = try await connectDaemonWithRetry(attempts: 20)
                    await replaceActiveClient(client, mode: .privilegedDaemon)
                    return HelperConnection(client: client, mode: .privilegedDaemon, handshake: ack)
                }
            }
            try await Task.sleep(for: .seconds(1))
        }
        throw HelperLifecycleError.daemonApprovalRequired
    }

    // Probes with a short-timeout client without poisoning `activeClient`, then upgrades to a
    // full-timeout client (35s) once a live helper is confirmed.
    func probeExistingHelperIfAvailable() async -> HelperConnection? {
        if let existing = activeClient,
           let ack = try? await existing.connectAndHandshake()
        {
            return HelperConnection(client: existing, mode: currentMode, handshake: ack)
        }
        if queryDaemonState() == .enabled {
            let probe = TsubasaXIPCClient(
                socketPath: TsubasaXIPCConstants.macOSDaemonSocketPath,
                clientVersion: appVersion,
                ioTimeoutSeconds: Self.probeTimeoutSeconds
            )
            if await (try? probe.connectAndHandshake()) != nil {
                await probe.disconnect()
                let fullClient = TsubasaXIPCClient(
                    socketPath: TsubasaXIPCConstants.macOSDaemonSocketPath,
                    clientVersion: appVersion,
                    ioTimeoutSeconds: Self.activeTimeoutSeconds
                )
                if let ack = try? await fullClient.connectAndHandshake() {
                    await replaceActiveClient(fullClient, mode: .privilegedDaemon)
                    return HelperConnection(client: fullClient, mode: .privilegedDaemon, handshake: ack)
                }
                await fullClient.disconnect()
            } else {
                await probe.disconnect()
            }
        }
        let userProbe = TsubasaXIPCClient(
            socketPath: paths.userHelperSocketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.probeTimeoutSeconds
        )
        if await (try? userProbe.connectAndHandshake()) != nil {
            await userProbe.disconnect()
            let fullClient = TsubasaXIPCClient(
                socketPath: paths.userHelperSocketPath,
                clientVersion: appVersion,
                ioTimeoutSeconds: Self.activeTimeoutSeconds
            )
            if let ack = try? await fullClient.connectAndHandshake() {
                await replaceActiveClient(fullClient, mode: .userMode)
                return HelperConnection(client: fullClient, mode: .userMode, handshake: ack)
            }
            await fullClient.disconnect()
        } else {
            await userProbe.disconnect()
        }
        return nil
    }

    func checkDaemonVersionMismatch(handshake: HandshakeAck) -> Bool {
        guard currentMode == .privilegedDaemon, appVersion != "dev" else { return false }
        return handshake.helperVersion != appVersion
    }

    func reregisterPrivilegedDaemon(stopRunningDaemonCore: Bool = true) async throws -> HelperConnection {
        try await withSerializedLifecycle {
            try await reregisterPrivilegedDaemonUnlocked(stopRunningDaemonCore: stopRunningDaemonCore)
        }
    }

    func removePrivilegedService() async throws {
        try await withSerializedLifecycle {
            if let client = activeClient {
                _ = try? await client.stopCore()
                _ = try? await client.recoverNetwork(force: true)
                await client.disconnect()
                activeClient = nil
            }
            if queryDaemonState() != .notRegistered {
                try await daemonService.unregister()
            }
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

    private func replaceActiveClient(_ newClient: TsubasaXIPCClient, mode: HelperRunMode) async {
        if let existing = activeClient, existing !== newClient {
            await existing.disconnect()
        }
        activeClient = newClient
        currentMode = mode
    }

    private func ensureClientUnlocked(preferPrivileged: Bool) async throws -> HelperConnection {
        let daemonStatus = queryDaemonState()
        if preferPrivileged || daemonStatus == .enabled {
            if let existing = activeClient, currentMode == .privilegedDaemon {
                do {
                    let ack = try await existing.connectAndHandshake()
                    return HelperConnection(client: existing, mode: .privilegedDaemon, handshake: ack)
                } catch is CancellationError {
                    throw CancellationError()
                } catch {
                    await existing.disconnect()
                    activeClient = nil
                }
            }
            if daemonStatus == .enabled {
                do {
                    let (client, ack) = try await connectDaemonWithRetry(attempts: 8)
                    await stopUserModeCoreAndProcess()
                    await replaceActiveClient(client, mode: .privilegedDaemon)
                    return HelperConnection(client: client, mode: .privilegedDaemon, handshake: ack)
                } catch is CancellationError {
                    throw CancellationError()
                } catch HelperLifecycleError.daemonApprovalRequired {
                    throw HelperLifecycleError.daemonApprovalRequired
                } catch {
                    if preferPrivileged {
                        // An enabled SMAppService daemon that cannot be reached typically indicates a
                        // stale process left behind after an in-place app update; unregister + register
                        // forces launchd to restart the daemon from the current app bundle.
                        return try await reregisterPrivilegedDaemonUnlocked(stopRunningDaemonCore: false)
                    }
                }
            } else if preferPrivileged {
                return try await registerAndConnectPrivilegedDaemonUnlocked(
                    retryTransientRegistration: false
                )
            }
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

    private func registerAndConnectPrivilegedDaemonUnlocked(
        retryTransientRegistration: Bool
    ) async throws -> HelperConnection {
        try Task.checkCancellation()
        await stopUserModeCoreAndProcess()
        try await registerDaemonService(retryTransient: retryTransientRegistration)

        if daemonService.status == .requiresApproval {
            throw HelperLifecycleError.daemonApprovalRequired
        }

        let (client, ack) = try await connectDaemonWithRetry(attempts: 25)
        await replaceActiveClient(client, mode: .privilegedDaemon)
        return HelperConnection(client: client, mode: .privilegedDaemon, handshake: ack)
    }

    private func reregisterPrivilegedDaemonUnlocked(
        stopRunningDaemonCore: Bool
    ) async throws -> HelperConnection {
        try Task.checkCancellation()
        await stopUserModeCoreAndProcess()
        if let client = activeClient {
            if stopRunningDaemonCore {
                _ = try? await client.stopCore()
            }
            await client.disconnect()
            activeClient = nil
        }
        try? await daemonService.unregister()
        try await Task.sleep(for: .milliseconds(500))
        return try await registerAndConnectPrivilegedDaemonUnlocked(retryTransientRegistration: true)
    }

    private func registerDaemonService(retryTransient: Bool) async throws {
        do {
            try daemonService.register()
        } catch {
            if daemonService.status == .requiresApproval {
                throw HelperLifecycleError.daemonApprovalRequired
            }
            guard retryTransient else {
                throw HelperLifecycleError.daemonRegistrationFailed(error.localizedDescription)
            }
            // BTM / launchd teardown after unregister() can briefly reject immediate register() with EPERM.
            try await Task.sleep(for: .milliseconds(600))
            do {
                try daemonService.register()
            } catch {
                if daemonService.status == .requiresApproval {
                    throw HelperLifecycleError.daemonApprovalRequired
                }
                throw HelperLifecycleError.daemonRegistrationFailed(error.localizedDescription)
            }
        }
    }

    private func launchAndConnectUserModeHelper() async throws -> HelperConnection {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: paths.bundledHelperURL.path) else {
            throw HelperLifecycleError.bundledBinaryMissing("tsubasax-helper")
        }
        guard fm.isExecutableFile(atPath: paths.bundledCoreURL.path) else {
            throw HelperLifecycleError.bundledBinaryMissing("tsubasax-core")
        }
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
            "--ui-crash-policy", "rollback:15",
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

    private func connectDaemonWithRetry(attempts: Int) async throws -> (TsubasaXIPCClient, HandshakeAck) {
        let probe = TsubasaXIPCClient(
            socketPath: TsubasaXIPCConstants.macOSDaemonSocketPath,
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
                    socketPath: TsubasaXIPCConstants.macOSDaemonSocketPath,
                    clientVersion: appVersion,
                    ioTimeoutSeconds: Self.activeTimeoutSeconds
                )
                let ack = try await fullClient.connectAndHandshake()
                return (fullClient, ack)
            } catch is CancellationError {
                await probe.disconnect()
                throw CancellationError()
            } catch {
                if daemonService.status == .requiresApproval {
                    await probe.disconnect()
                    throw HelperLifecycleError.daemonApprovalRequired
                }
                lastError = error.localizedDescription
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        await probe.disconnect()
        if daemonService.status == .requiresApproval {
            throw HelperLifecycleError.daemonApprovalRequired
        }
        throw HelperLifecycleError.daemonTimeout(lastError)
    }

    private func stopUserModeCoreAndProcess() async {
        if currentMode == .userMode, let client = activeClient {
            _ = try? await client.stopCore(gracefulTimeoutMS: 3000)
            await client.disconnect()
            activeClient = nil
        }
        await stopUserModeHelperProcessAsync()
    }

    private func stopUserModeHelperProcessAsync() async {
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
