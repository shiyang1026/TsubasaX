import AppKit
import Foundation
import OroDesktopCore
import ServiceManagement

enum HelperRunMode: Equatable {
    case userMode
    case privilegedDaemon

    var displayLabel: String {
        switch self {
        case .userMode:
            return "用户态 Helper（免提权）"
        case .privilegedDaemon:
            return "系统特权服务（支持 TUN）"
        }
    }
}

enum HelperDaemonState: Equatable {
    case notRegistered
    case enabled
    case requiresApproval
    case notFound

    var displayLabel: String {
        switch self {
        case .notRegistered:
            return "未安装（按需启用）"
        case .enabled:
            return "已启用"
        case .requiresApproval:
            return "等待系统设置批准"
        case .notFound:
            return "未找到服务配置"
        }
    }
}

enum HelperLifecycleError: LocalizedError {
    case bundledBinaryMissing(String)
    case userHelperLaunchFailed(String)
    case daemonApprovalRequired
    case daemonRegistrationFailed(String)
    case daemonTimeout

    var errorDescription: String? {
        switch self {
        case let .bundledBinaryMissing(name):
            return "应用包内缺少组件 \(name)，请重新安装 TsubasaX"
        case let .userHelperLaunchFailed(reason):
            return "无法启动本地代理辅助进程：\(reason)"
        case .daemonApprovalRequired:
            return "请在「系统设置 → 通用 → 登录项与扩展」中允许 TsubasaX 后台特权服务"
        case let .daemonRegistrationFailed(reason):
            return "注册系统特权服务失败：\(reason)"
        case .daemonTimeout:
            return "连接后台服务超时，请重试或检查系统设置"
        }
    }
}

struct HelperConnection {
    let client: OroIPCClient
    let mode: HelperRunMode
    let handshake: HandshakeAck
}

@MainActor
final class HelperLifecycleManager {
    static let daemonPlistName = "io.github.shiyang1026.tsubasax.helper.plist"
    private static let activeTimeoutSeconds = 35
    private static let probeTimeoutSeconds = 3

    private let paths: MacAppPaths
    private let appVersion: String
    private var userHelperProcess: Process?
    private var activeClient: OroIPCClient?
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

    func currentActiveClient() -> OroIPCClient? {
        activeClient
    }

    func ensureClient(preferPrivileged: Bool) async throws -> HelperConnection {
        let daemonStatus = queryDaemonState()
        if preferPrivileged || daemonStatus == .enabled {
            if let existing = activeClient, currentMode == .privilegedDaemon,
               let ack = try? await existing.connectAndHandshake()
            {
                return HelperConnection(client: existing, mode: .privilegedDaemon, handshake: ack)
            }
            if daemonStatus == .enabled {
                if let (client, ack) = try? await connectDaemonWithRetry(attempts: 8) {
                    await stopUserModeCoreAndProcess()
                    activeClient = client
                    currentMode = .privilegedDaemon
                    return HelperConnection(client: client, mode: .privilegedDaemon, handshake: ack)
                }
            }
            if preferPrivileged {
                return try await registerAndConnectPrivilegedDaemon()
            }
        }

        if let existing = activeClient, currentMode == .userMode,
           let ack = try? await existing.connectAndHandshake()
        {
            return HelperConnection(client: existing, mode: .userMode, handshake: ack)
        }
        return try await launchAndConnectUserModeHelper()
    }

    func registerAndConnectPrivilegedDaemon() async throws -> HelperConnection {
        await stopUserModeCoreAndProcess()
        do {
            try daemonService.register()
        } catch {
            if daemonService.status == .requiresApproval {
                throw HelperLifecycleError.daemonApprovalRequired
            }
            throw HelperLifecycleError.daemonRegistrationFailed(error.localizedDescription)
        }

        if daemonService.status == .requiresApproval {
            throw HelperLifecycleError.daemonApprovalRequired
        }

        let (client, ack) = try await connectDaemonWithRetry(attempts: 25)
        activeClient = client
        currentMode = .privilegedDaemon
        return HelperConnection(client: client, mode: .privilegedDaemon, handshake: ack)
    }

    func waitForDaemonApprovalAndConnect(maxWaitSeconds: Int = 60) async throws -> HelperConnection {
        for _ in 0..<maxWaitSeconds {
            try Task.checkCancellation()
            if queryDaemonState() == .enabled {
                await stopUserModeCoreAndProcess()
                let (client, ack) = try await connectDaemonWithRetry(attempts: 20)
                activeClient = client
                currentMode = .privilegedDaemon
                return HelperConnection(client: client, mode: .privilegedDaemon, handshake: ack)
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
            let probe = OroIPCClient(
                socketPath: OroIPCConstants.macOSDaemonSocketPath,
                clientVersion: appVersion,
                ioTimeoutSeconds: Self.probeTimeoutSeconds
            )
            if await (try? probe.connectAndHandshake()) != nil {
                await probe.disconnect()
                let fullClient = OroIPCClient(
                    socketPath: OroIPCConstants.macOSDaemonSocketPath,
                    clientVersion: appVersion,
                    ioTimeoutSeconds: Self.activeTimeoutSeconds
                )
                if let ack = try? await fullClient.connectAndHandshake() {
                    activeClient = fullClient
                    currentMode = .privilegedDaemon
                    return HelperConnection(client: fullClient, mode: .privilegedDaemon, handshake: ack)
                }
            } else {
                await probe.disconnect()
            }
        }
        let userProbe = OroIPCClient(
            socketPath: paths.userHelperSocketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.probeTimeoutSeconds
        )
        if await (try? userProbe.connectAndHandshake()) != nil {
            await userProbe.disconnect()
            let fullClient = OroIPCClient(
                socketPath: paths.userHelperSocketPath,
                clientVersion: appVersion,
                ioTimeoutSeconds: Self.activeTimeoutSeconds
            )
            if let ack = try? await fullClient.connectAndHandshake() {
                activeClient = fullClient
                currentMode = .userMode
                return HelperConnection(client: fullClient, mode: .userMode, handshake: ack)
            }
        } else {
            await userProbe.disconnect()
        }
        return nil
    }

    func checkDaemonVersionMismatch(handshake: HandshakeAck) -> Bool {
        guard currentMode == .privilegedDaemon, appVersion != "dev" else { return false }
        return handshake.helperVersion != appVersion
    }

    func reregisterPrivilegedDaemon() async throws -> HelperConnection {
        if let client = activeClient {
            _ = try? await client.stopCore()
            await client.disconnect()
            activeClient = nil
        }
        try? await daemonService.unregister()
        try await Task.sleep(for: .milliseconds(300))
        return try await registerAndConnectPrivilegedDaemon()
    }

    func removePrivilegedService() async throws {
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
    private func launchAndConnectUserModeHelper() async throws -> HelperConnection {
        let fm = FileManager.default
        guard fm.isExecutableFile(atPath: paths.bundledHelperURL.path) else {
            throw HelperLifecycleError.bundledBinaryMissing("oro-helper")
        }
        guard fm.isExecutableFile(atPath: paths.bundledCoreURL.path) else {
            throw HelperLifecycleError.bundledBinaryMissing("oro-core")
        }
        paths.ensureDirectoriesExist()

        let existingClient = OroIPCClient(
            socketPath: paths.userHelperSocketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.activeTimeoutSeconds
        )
        if let ack = try? await existingClient.connectAndHandshake() {
            activeClient = existingClient
            currentMode = .userMode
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

        let client = OroIPCClient(
            socketPath: paths.userHelperSocketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.activeTimeoutSeconds
        )
        for _ in 0..<25 {
            try Task.checkCancellation()
            if !proc.isRunning {
                throw HelperLifecycleError.userHelperLaunchFailed("辅助进程提前退出（退出码 \(proc.terminationStatus)）")
            }
            if let ack = try? await client.connectAndHandshake() {
                activeClient = client
                currentMode = .userMode
                return HelperConnection(client: client, mode: .userMode, handshake: ack)
            }
            try await Task.sleep(for: .milliseconds(120))
        }
        throw HelperLifecycleError.daemonTimeout
    }

    private func connectDaemonWithRetry(attempts: Int) async throws -> (OroIPCClient, HandshakeAck) {
        let client = OroIPCClient(
            socketPath: OroIPCConstants.macOSDaemonSocketPath,
            clientVersion: appVersion,
            ioTimeoutSeconds: Self.activeTimeoutSeconds
        )
        for _ in 0..<attempts {
            try Task.checkCancellation()
            if let ack = try? await client.connectAndHandshake() {
                return (client, ack)
            }
            try await Task.sleep(for: .milliseconds(200))
        }
        await client.disconnect()
        throw HelperLifecycleError.daemonTimeout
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
