import Foundation
@preconcurrency import NetworkExtension
import TsubasaXCoreBridge
import TsubasaXShared

public enum TunnelManagerError: LocalizedError {
    case permissionDenied
    case configurationNotFound
    case sessionUnavailable
    case ipcFailed(String)

    public var errorDescription: String? {
        switch self {
        case .permissionDenied:
            return "未授予 VPN 配置权限，请在系统弹窗中点击“允许”或前往系统设置重新启用"
        case .configurationNotFound:
            return "尚未创建系统 VPN 配置"
        case .sessionUnavailable:
            return "VPN 会话当前不可用"
        case let .ipcFailed(msg):
            return msg
        }
    }
}

@MainActor
final class TunnelManagerClient {
    private var manager: NETunnelProviderManager?
    private nonisolated(unsafe) var statusObserver: NSObjectProtocol?
    private let tunnelBundleID: String
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    var onStatusChange: (@MainActor (NEVPNStatus) -> Void)?

    init(tunnelBundleID: String = TsubasaXConstants.resolvedTunnelBundleID()) {
        self.tunnelBundleID = tunnelBundleID
        let enc = AtomicFileStore.makeDefaultEncoder()
        enc.outputFormatting = [.sortedKeys]
        encoder = enc
        decoder = AtomicFileStore.makeDefaultDecoder()
        observeStatusChanges()
    }

    deinit {
        if let statusObserver {
            NotificationCenter.default.removeObserver(statusObserver)
        }
    }

    var currentStatus: NEVPNStatus {
        manager?.connection.status ?? .invalid
    }

    var hasInstalledManager: Bool {
        manager != nil
    }

    var connectedDate: Date? {
        manager?.connection.connectedDate
    }

    func loadExistingManager() async throws -> NEVPNStatus {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        if let matched = managers.first(where: { isMatchingManager($0) }) {
            manager = matched
            return matched.connection.status
        }
        manager = nil
        return .disconnected
    }

    func configureAndStart(
        networkSettings: MobileNetworkSettings,
        onWillStartTunnel: (@MainActor () -> Void)? = nil
    ) async throws {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let activeManager = managers.first(where: { isMatchingManager($0) }) ?? NETunnelProviderManager()

        let proto = (activeManager.protocolConfiguration as? NETunnelProviderProtocol) ?? NETunnelProviderProtocol()
        proto.providerBundleIdentifier = tunnelBundleID
        proto.serverAddress = "TsubasaX"
        proto.includeAllNetworks = networkSettings.includeAllNetworks
        proto.excludeLocalNetworks = networkSettings.excludeLocalNetworks
        proto.excludeAPNs = networkSettings.excludeAPNs
        proto.excludeCellularServices = networkSettings.excludeCellularServices

        activeManager.protocolConfiguration = proto
        activeManager.localizedDescription = "TsubasaX"
        activeManager.isEnabled = true

        if networkSettings.onDemandEnabled {
            let connectRule = NEOnDemandRuleConnect()
            connectRule.interfaceTypeMatch = .any
            activeManager.onDemandRules = [connectRule]
            activeManager.isOnDemandEnabled = true
        } else {
            activeManager.onDemandRules = []
            activeManager.isOnDemandEnabled = false
        }

        do {
            try await activeManager.saveToPreferences()
            // Reload preferences immediately after first save to avoid iOS NETunnelProviderManager sync bug.
            try await activeManager.loadFromPreferences()
        } catch let neErr as NEVPNError where neErr.code == .configurationReadWriteFailed
            || neErr.code == .configurationDisabled
        {
            throw TunnelManagerError.permissionDenied
        }

        manager = activeManager
        onWillStartTunnel?()
        try activeManager.connection.startVPNTunnel()
    }

    func stop() async {
        guard let activeManager = manager else { return }
        if activeManager.isOnDemandEnabled {
            activeManager.isOnDemandEnabled = false
            try? await activeManager.saveToPreferences()
            try? await activeManager.loadFromPreferences()
        }
        activeManager.connection.stopVPNTunnel()
    }

    func stopAndWait(timeoutSeconds: Double = 5.0) async {
        await stop()
        let deadline = Date().addingTimeInterval(timeoutSeconds)
        while currentStatus != .disconnected, currentStatus != .invalid, Date() < deadline {
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    func removePreferences() async throws {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        for item in managers where isMatchingManager(item) {
            item.connection.stopVPNTunnel()
            try await item.removeFromPreferences()
        }
        manager = nil
    }

    func sendMessage(
        _ request: AppMessageRequest,
        timeoutSeconds: Double = 8.0
    ) async throws -> AppMessageResponse {
        guard let session = manager?.connection as? NETunnelProviderSession else {
            throw TunnelManagerError.sessionUnavailable
        }
        let payload = try encoder.encode(request)
        let responseData = try await sendProviderMessageWithTimeout(
            session: session,
            payload: payload,
            timeoutSeconds: timeoutSeconds
        )
        guard let responseData, !responseData.isEmpty else {
            throw TunnelManagerError.ipcFailed("扩展未返回有效响应")
        }
        let decoded = try decoder.decode(AppMessageResponse.self, from: responseData)
        if !decoded.ok {
            throw TunnelManagerError.ipcFailed(decoded.error ?? "扩展请求执行失败")
        }
        return decoded
    }

    private func sendProviderMessageWithTimeout(
        session: NETunnelProviderSession,
        payload: Data,
        timeoutSeconds: Double
    ) async throws -> Data? {
        let gate = IPCResponseGate()
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                gate.arm(continuation: continuation, timeoutSeconds: timeoutSeconds)
                do {
                    try session.sendProviderMessage(payload) { reply in
                        gate.resolve(.success(reply))
                    }
                } catch {
                    gate.resolve(.failure(error))
                }
            }
        } onCancel: {
            gate.resolve(.failure(CancellationError()))
        }
    }

    private func isMatchingManager(_ candidate: NETunnelProviderManager) -> Bool {
        guard let proto = candidate.protocolConfiguration as? NETunnelProviderProtocol else {
            return false
        }
        return proto.providerBundleIdentifier == tunnelBundleID
    }

    private func observeStatusChanges() {
        statusObserver = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let connection = notification.object as? NEVPNConnection else { return }
            let status = connection.status
            let connID = ObjectIdentifier(connection)
            // Observer queue is .main, so dispatch synchronously on MainActor to preserve NE event ordering.
            MainActor.assumeIsolated {
                guard let self else { return }
                if let currentConn = self.manager?.connection, ObjectIdentifier(currentConn) != connID {
                    return
                }
                self.onStatusChange?(status)
            }
        }
    }
}

private final class IPCResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data?, any Error>?
    private var timer: DispatchSourceTimer?
    private var resolved = false

    func arm(continuation: CheckedContinuation<Data?, any Error>, timeoutSeconds: Double) {
        lock.lock()
        if resolved {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        let clamped = max(1.0, timeoutSeconds)
        source.schedule(deadline: .now() + clamped)
        source.setEventHandler { [weak self] in
            self?.resolve(.failure(TunnelManagerError.ipcFailed("扩展服务响应超时")))
        }
        timer = source
        lock.unlock()
        source.resume()
    }

    func resolve(_ result: Result<Data?, any Error>) {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        resolved = true
        let cont = continuation
        let activeTimer = timer
        continuation = nil
        timer = nil
        lock.unlock()
        activeTimer?.cancel()
        cont?.resume(with: result)
    }
}
