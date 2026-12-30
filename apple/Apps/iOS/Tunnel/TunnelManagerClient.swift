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

public enum TunnelConnectWaitResult: Sendable, Equatable {
    case connected
    case failed
    case timedOut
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

    var isSystemOnDemandEnabled: Bool {
        manager?.isOnDemandEnabled ?? false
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
        if let existing = manager,
           existing.connection.status != .invalid,
           matchesDesiredConfiguration(existing, networkSettings: networkSettings)
        {
            if await tryStartCachedManager(existing, onWillStartTunnel: onWillStartTunnel) {
                return
            }
            manager = nil
        }

        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        let existingManager = managers.first(where: { isMatchingManager($0) })
        let activeManager = existingManager ?? NETunnelProviderManager()
        let needsSave = existingManager == nil
            || !matchesDesiredConfiguration(activeManager, networkSettings: networkSettings)

        if needsSave {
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
            applyOnDemand(networkSettings.onDemandEnabled, to: activeManager)

            do {
                try await activeManager.saveToPreferences()
                // Reload preferences immediately after save to avoid iOS NETunnelProviderManager sync bug.
                try await activeManager.loadFromPreferences()
            } catch let neErr as NEVPNError where neErr.code == .configurationReadWriteFailed
                || neErr.code == .configurationDisabled
            {
                throw TunnelManagerError.permissionDenied
            }
        }

        manager = activeManager
        onWillStartTunnel?()
        try activeManager.connection.startVPNTunnel()

        // After saveToPreferences(), nesessionmanager occasionally drops the first startVPNTunnel()
        // while still committing the updated profile; retry once if status stays disconnected.
        if needsSave,
           activeManager.connection.status == .disconnected || activeManager.connection.status == .invalid
        {
            for _ in 0..<5 {
                try? await Task.sleep(for: .milliseconds(50))
                let status = activeManager.connection.status
                if status != .disconnected, status != .invalid {
                    break
                }
            }
            if activeManager.connection.status == .disconnected || activeManager.connection.status == .invalid {
                try activeManager.connection.startVPNTunnel()
            }
        }
    }

    func refreshSystemOnDemandState() async -> Bool {
        let managers = await (try? NETunnelProviderManager.loadAllFromPreferences()) ?? []
        guard let activeManager = managers.first(where: { isMatchingManager($0) }) ?? manager else {
            return false
        }
        try? await activeManager.loadFromPreferences()
        manager = activeManager
        let hasRules = !(activeManager.onDemandRules?.isEmpty ?? true)
        return activeManager.isOnDemandEnabled || hasRules
    }

    func syncOnDemandPreference(_ enabled: Bool) async throws {
        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        guard let activeManager = managers.first(where: { isMatchingManager($0) }) else {
            return
        }
        let hasRules = !(activeManager.onDemandRules?.isEmpty ?? true)
        if activeManager.isOnDemandEnabled == enabled, enabled == hasRules {
            manager = activeManager
            return
        }
        applyOnDemand(enabled, to: activeManager)
        try await activeManager.saveToPreferences()
        try await activeManager.loadFromPreferences()
        manager = activeManager
    }

    func disarmOnDemandAndStopIfNeeded(stopIfReconnecting: Bool) async {
        let managers = await (try? NETunnelProviderManager.loadAllFromPreferences()) ?? []
        guard let activeManager = managers.first(where: { isMatchingManager($0) }) ?? manager else {
            return
        }
        try? await activeManager.loadFromPreferences()
        let hasRules = !(activeManager.onDemandRules?.isEmpty ?? true)
        if activeManager.isOnDemandEnabled || hasRules {
            applyOnDemand(false, to: activeManager)
            try? await activeManager.saveToPreferences()
            try? await activeManager.loadFromPreferences()
        }
        manager = activeManager
        if stopIfReconnecting {
            let status = activeManager.connection.status
            if status == .connecting || status == .reasserting || status == .connected {
                activeManager.connection.stopVPNTunnel()
            }
        }
    }

    func stop() async {
        if manager == nil {
            _ = try? await loadExistingManager()
        }
        guard let activeManager = manager else { return }
        // Refresh from system preferences first in case On-Demand was enabled in iOS Settings.
        try? await activeManager.loadFromPreferences()
        let hasRules = !(activeManager.onDemandRules?.isEmpty ?? true)
        if activeManager.isOnDemandEnabled || hasRules {
            applyOnDemand(false, to: activeManager)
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

    func waitUntilConnected(timeoutSeconds: Double = 15.0) async -> TunnelConnectWaitResult {
        if currentStatus == .connected {
            return .connected
        }
        guard manager != nil else {
            return .failed
        }
        let deadline = Date().addingTimeInterval(max(1.0, timeoutSeconds))
        let gate = TunnelStatusWaitGate(
            initialConnecting: currentStatus == .connecting || currentStatus == .reasserting
        )
        let observer = NotificationCenter.default.addObserver(
            forName: .NEVPNStatusDidChange,
            object: manager?.connection,
            queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else {
                    gate.resolve(.failed)
                    return
                }
                gate.observeStatus(self.currentStatus)
            }
        }
        defer { NotificationCenter.default.removeObserver(observer) }

        let remaining = max(0.1, deadline.timeIntervalSinceNow)
        let watchdog = Task { @MainActor [weak self] in
            while !Task.isCancelled, Date() < deadline {
                guard let self else {
                    gate.resolve(.failed)
                    return
                }
                if gate.observeStatus(currentStatus) {
                    return
                }
                try? await Task.sleep(for: .milliseconds(120))
            }
            if !Task.isCancelled {
                gate.resolve(self?.currentStatus == .connected ? .connected : .timedOut)
            }
        }
        defer { watchdog.cancel() }

        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                gate.arm(continuation: continuation, timeoutSeconds: remaining)
                gate.observeStatus(self.currentStatus)
            }
        } onCancel: {
            gate.resolve(.failed)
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
}

extension TunnelManagerClient {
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

    private func tryStartCachedManager(
        _ existing: NETunnelProviderManager,
        onWillStartTunnel: (@MainActor () -> Void)?
    ) async -> Bool {
        do {
            onWillStartTunnel?()
            try existing.connection.startVPNTunnel()
        } catch {
            return false
        }
        let initialStatus = existing.connection.status
        if initialStatus == .connecting || initialStatus == .connected || initialStatus == .reasserting {
            return true
        }
        if initialStatus == .invalid {
            return false
        }
        // Confirm the cached manager actually leaves .disconnected before skipping preference reload.
        for _ in 0..<10 {
            try? await Task.sleep(for: .milliseconds(20))
            let status = existing.connection.status
            if status == .connecting || status == .connected || status == .reasserting {
                return true
            }
            if status == .invalid {
                return false
            }
        }
        return false
    }

    private func matchesDesiredConfiguration(
        _ target: NETunnelProviderManager,
        networkSettings: MobileNetworkSettings
    ) -> Bool {
        guard target.isEnabled,
              target.localizedDescription == "TsubasaX",
              let proto = target.protocolConfiguration as? NETunnelProviderProtocol,
              proto.providerBundleIdentifier == tunnelBundleID,
              proto.serverAddress == "TsubasaX",
              proto.includeAllNetworks == networkSettings.includeAllNetworks,
              proto.excludeLocalNetworks == networkSettings.excludeLocalNetworks,
              proto.excludeAPNs == networkSettings.excludeAPNs,
              proto.excludeCellularServices == networkSettings.excludeCellularServices,
              target.isOnDemandEnabled == networkSettings.onDemandEnabled
        else {
            return false
        }
        let rules = target.onDemandRules ?? []
        if networkSettings.onDemandEnabled {
            guard rules.count == 1,
                  let connectRule = rules.first as? NEOnDemandRuleConnect,
                  connectRule.interfaceTypeMatch == .any
            else {
                return false
            }
            return true
        }
        return rules.isEmpty
    }

    private func applyOnDemand(_ enabled: Bool, to target: NETunnelProviderManager) {
        if enabled {
            let connectRule = NEOnDemandRuleConnect()
            connectRule.interfaceTypeMatch = .any
            target.onDemandRules = [connectRule]
            target.isOnDemandEnabled = true
        } else {
            target.onDemandRules = []
            target.isOnDemandEnabled = false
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
