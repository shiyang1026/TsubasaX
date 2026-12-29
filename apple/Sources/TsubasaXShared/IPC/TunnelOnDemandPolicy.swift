import Foundation

// Mirrors Apple NetworkExtension NEProviderStopReason raw values without importing NetworkExtension in shared layer.
public enum TunnelProviderStopReason: Int, Sendable, Equatable {
    case none = 0
    case userInitiated = 1
    case providerFailed = 2
    case noNetworkAvailable = 3
    case unrecoverableNetworkChange = 4
    case providerDisabled = 5
    case authenticationCanceled = 6
    case configurationFailed = 7
    case idleTimeout = 8
    case configurationDisabled = 9
    case configurationRemoved = 10
    case superceded = 11
    case userLogout = 12
    case userSwitch = 13
    case connectionFailed = 14
    case sleep = 15
    case appUpdate = 16
    case internalError = 17

    public var isUserInitiated: Bool {
        self == .userInitiated
    }

    public var logLabel: String {
        switch self {
        case .none: return "none"
        case .userInitiated: return "user_initiated"
        case .providerFailed: return "provider_failed"
        case .noNetworkAvailable: return "no_network_available"
        case .unrecoverableNetworkChange: return "unrecoverable_network_change"
        case .providerDisabled: return "provider_disabled"
        case .authenticationCanceled: return "authentication_canceled"
        case .configurationFailed: return "configuration_failed"
        case .idleTimeout: return "idle_timeout"
        case .configurationDisabled: return "configuration_disabled"
        case .configurationRemoved: return "configuration_removed"
        case .superceded: return "superceded"
        case .userLogout: return "user_logout"
        case .userSwitch: return "user_switch"
        case .connectionFailed: return "connection_failed"
        case .sleep: return "sleep"
        case .appUpdate: return "app_update"
        case .internalError: return "internal_error"
        }
    }
}

public enum TunnelOnDemandDisarmReason: Sendable, Equatable {
    case crashLoopCircuitTripped
    case externalUserInitiatedStop
    case preferenceDisabledMismatch
}

public struct TunnelOnDemandEvaluationInput: Sendable, Equatable {
    public let userPreferenceEnabled: Bool
    public let systemOnDemandEnabled: Bool
    public let sentinel: ExtensionSentinel?
    public let crashHistory: CrashHistoryRecord
    public let isAppInitiatedConnect: Bool
    public let isAppInitiatedDisconnect: Bool
    public let isAppReconnecting: Bool
    public let now: Date

    public init(
        userPreferenceEnabled: Bool,
        systemOnDemandEnabled: Bool,
        sentinel: ExtensionSentinel?,
        crashHistory: CrashHistoryRecord,
        isAppInitiatedConnect: Bool = false,
        isAppInitiatedDisconnect: Bool,
        isAppReconnecting: Bool,
        now: Date = Date()
    ) {
        self.userPreferenceEnabled = userPreferenceEnabled
        self.systemOnDemandEnabled = systemOnDemandEnabled
        self.sentinel = sentinel
        self.crashHistory = crashHistory
        self.isAppInitiatedConnect = isAppInitiatedConnect
        self.isAppInitiatedDisconnect = isAppInitiatedDisconnect
        self.isAppReconnecting = isAppReconnecting
        self.now = now
    }
}

public enum TunnelOnDemandCoordinator {
    // Decides whether the containing app should disarm system NETunnelProviderManager.isOnDemandEnabled
    // to stop iOS Control Center / Settings disconnects or crash-loop cooldowns from immediately reconnecting.
    public static func disarmReason(for input: TunnelOnDemandEvaluationInput) -> TunnelOnDemandDisarmReason? {
        guard input.systemOnDemandEnabled else { return nil }

        if !input.isAppInitiatedConnect,
           let until = input.crashHistory.circuitTrippedUntil,
           until > input.now
        {
            return .crashLoopCircuitTripped
        }

        if !input.userPreferenceEnabled {
            return .preferenceDisabledMismatch
        }

        if !input.isAppInitiatedConnect,
           !input.isAppReconnecting,
           !input.isAppInitiatedDisconnect,
           let rawReason = input.sentinel?.effectiveCleanStopReason,
           TunnelProviderStopReason(rawValue: rawReason) == .userInitiated
        {
            return .externalUserInitiatedStop
        }

        return nil
    }
}
