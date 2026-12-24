import Foundation

public enum HomeBannerKind: Sendable, Equatable {
    case circuitBreakerTripped(remainingSeconds: Int, summary: String)
    case crashDetected(summary: String)
    case vpnPermissionDenied
    case lastError(message: String)
    case pendingConfigChanges
    case ipcStale
    case recovering
    case degraded(isTCPFallback: Bool)
    case notice(message: String)
}

public struct HomeBannerInput: Sendable, Equatable {
    public let crashHistory: CrashHistoryRecord
    public let now: Date
    public let vpnPermissionDenied: Bool
    public let lastErrorMessage: String?
    public let hasPendingConfigChanges: Bool
    public let isTunnelActive: Bool
    public let lifecycleState: ConnectionLifecycleState
    public let isTCPFallback: Bool
    public let isIPCStale: Bool
    public let bannerMessage: String?

    public init(
        crashHistory: CrashHistoryRecord = CrashHistoryRecord(),
        now: Date = Date(),
        vpnPermissionDenied: Bool = false,
        lastErrorMessage: String? = nil,
        hasPendingConfigChanges: Bool = false,
        isTunnelActive: Bool = false,
        lifecycleState: ConnectionLifecycleState = .disconnected,
        isTCPFallback: Bool = false,
        isIPCStale: Bool = false,
        bannerMessage: String? = nil
    ) {
        self.crashHistory = crashHistory
        self.now = now
        self.vpnPermissionDenied = vpnPermissionDenied
        self.lastErrorMessage = lastErrorMessage
        self.hasPendingConfigChanges = hasPendingConfigChanges
        self.isTunnelActive = isTunnelActive
        self.lifecycleState = lifecycleState
        self.isTCPFallback = isTCPFallback
        self.isIPCStale = isIPCStale
        self.bannerMessage = bannerMessage
    }
}

public enum HomeBannerResolver {
    public static func remainingCircuitCooldownSeconds(
        crashHistory: CrashHistoryRecord,
        now: Date = Date()
    ) -> Int? {
        guard let until = crashHistory.circuitTrippedUntil, until > now else {
            return nil
        }
        return max(1, Int(ceil(until.timeIntervalSince(now))))
    }

    public static func resolve(_ input: HomeBannerInput) -> HomeBannerKind? {
        if let remaining = remainingCircuitCooldownSeconds(crashHistory: input.crashHistory, now: input.now) {
            let summary = sanitizedSummary(
                input.crashHistory.lastSummary,
                fallback: "代理服务在短时间内多次异常中断，已暂停自动重连。"
            )
            return .circuitBreakerTripped(remainingSeconds: remaining, summary: summary)
        }
        if !input.crashHistory.abnormalExitTimestamps.isEmpty {
            let summary = sanitizedSummary(
                input.crashHistory.lastSummary,
                fallback: "上次代理连接异常中断，可导出诊断包协助排查。"
            )
            return .crashDetected(summary: summary)
        }
        if input.vpnPermissionDenied {
            return .vpnPermissionDenied
        }
        if let errorText = trimmedNonEmpty(input.lastErrorMessage) {
            return .lastError(message: errorText)
        }
        if input.hasPendingConfigChanges, input.isTunnelActive {
            return .pendingConfigChanges
        }
        if input.isIPCStale, input.isTunnelActive {
            return .ipcStale
        }
        if input.lifecycleState == .recovering {
            return .recovering
        }
        if input.lifecycleState == .degraded || (input.isTunnelActive && input.isTCPFallback) {
            return .degraded(isTCPFallback: input.isTCPFallback)
        }
        if let notice = trimmedNonEmpty(input.bannerMessage) {
            return .notice(message: notice)
        }
        return nil
    }

    private static func trimmedNonEmpty(_ text: String?) -> String? {
        guard let text else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private static func sanitizedSummary(_ raw: String?, fallback: String) -> String {
        trimmedNonEmpty(raw) ?? fallback
    }
}
