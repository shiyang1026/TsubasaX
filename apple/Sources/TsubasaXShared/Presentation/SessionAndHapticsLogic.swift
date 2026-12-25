import Foundation

public struct LastSessionSummary: Sendable, Equatable {
    public let startedAt: Date
    public let endedAt: Date
    public let downloadBytes: UInt64
    public let uploadBytes: UInt64
    public let peakConnections: Int

    public init(
        startedAt: Date,
        endedAt: Date,
        downloadBytes: UInt64,
        uploadBytes: UInt64,
        peakConnections: Int
    ) {
        self.startedAt = startedAt
        self.endedAt = endedAt
        self.downloadBytes = downloadBytes
        self.uploadBytes = uploadBytes
        self.peakConnections = max(0, peakConnections)
    }

    public var durationSeconds: TimeInterval {
        max(0, endedAt.timeIntervalSince(startedAt))
    }

    public var totalBytes: UInt64 {
        downloadBytes &+ uploadBytes
    }

    public var formattedDuration: String {
        let totalMinutes = Int(durationSeconds) / 60
        if totalMinutes < 1 {
            let secs = max(1, Int(durationSeconds))
            return "\(secs)s"
        }
        let hours = totalMinutes / 60
        let minutes = totalMinutes % 60
        if hours == 0 {
            return "\(minutes)m"
        }
        return minutes == 0 ? "\(hours)h" : "\(hours)h \(minutes)m"
    }

    public func formattedEndedAgo(relativeTo now: Date = Date()) -> String {
        let elapsed = max(0, now.timeIntervalSince(endedAt))
        if elapsed < 60 {
            return "刚刚结束"
        }
        let minutes = Int(elapsed) / 60
        if minutes < 60 {
            return "\(minutes) 分钟前"
        }
        let hours = minutes / 60
        if hours < 24 {
            return "\(hours) 小时前"
        }
        return "此前会话"
    }
}

public enum TunnelHapticOutcome: Sendable, Equatable {
    case connected
    case disconnected
    case failed
}

public struct TunnelHapticEvent: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let outcome: TunnelHapticOutcome

    public init(id: UUID = UUID(), outcome: TunnelHapticOutcome) {
        self.id = id
        self.outcome = outcome
    }
}

// Tracks user-initiated tunnel transitions so completion haptics never fire on cold launch,
// foreground resume, or passive background network fluctuations.
public struct TunnelOutcomeTracker: Sendable {
    private enum PendingAction {
        case connect
        case disconnect
    }

    private var pendingAction: PendingAction?

    public init() {}

    public mutating func markUserConnectRequested() {
        pendingAction = .connect
    }

    public mutating func markUserDisconnectRequested() {
        pendingAction = .disconnect
    }

    public mutating func clearPending() {
        pendingAction = nil
    }

    public mutating func resolve(
        lifecycleState: ConnectionLifecycleState,
        didFail: Bool = false
    ) -> TunnelHapticOutcome? {
        guard let action = pendingAction else { return nil }
        switch action {
        case .connect:
            if didFail {
                pendingAction = nil
                return .failed
            }
            switch lifecycleState {
            case .connected, .degraded:
                pendingAction = nil
                return .connected
            case .disconnected:
                pendingAction = nil
                return .failed
            case .authorizing, .connecting, .disconnecting, .recovering:
                return nil
            }
        case .disconnect:
            if lifecycleState == .disconnected {
                pendingAction = nil
                return .disconnected
            }
            return nil
        }
    }
}

public enum TsubasaXChannelIndicator: Sendable, Equatable {
    case quiesced
    case faketcp
    case idle
    case udp
    case tcpFallback

    public init?(telemetry: TsubasaOutboundTelemetry?) {
        guard let telemetry else { return nil }
        if telemetry.quiesced {
            self = .quiesced
            return
        }
        if telemetry.activeTransport == "faketcp" {
            self = .faketcp
            return
        }
        switch telemetry.channelMode {
        case "idle":
            self = .idle
        case "udp_streams_bbr", "udp_packet":
            self = .udp
        case "tcp_tls", "tcp", "anytls":
            self = .tcpFallback
        default:
            return nil
        }
    }

    public var title: String {
        switch self {
        case .quiesced: "休眠"
        case .faketcp: "伪装"
        case .idle: "空闲"
        case .udp: "UDP"
        case .tcpFallback: "兼容"
        }
    }
}

// Reduces PacketTunnel IPC wakeups on non-telemetry tabs and under iOS Low Power Mode.
public enum TelemetryPollingCadence {
    public static func intervalMilliseconds(
        isLiveTelemetryVisible: Bool,
        isLowPowerMode: Bool
    ) -> Int {
        switch (isLiveTelemetryVisible, isLowPowerMode) {
        case (true, false):
            return 1500
        case (true, true):
            return 3000
        case (false, false):
            return 6000
        case (false, true):
            return 10000
        }
    }
}
