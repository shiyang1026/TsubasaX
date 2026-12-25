import Foundation

public enum LinkHealthStatus: Sendable, Equatable {
    case healthy
    case mildLoss(rate: Double)
    case degradedLoss(rate: Double)
    case tcpFallback

    public var isDegraded: Bool {
        switch self {
        case .degradedLoss, .tcpFallback:
            return true
        case .healthy, .mildLoss:
            return false
        }
    }

    public var hasElevatedLoss: Bool {
        switch self {
        case .mildLoss, .degradedLoss:
            return true
        case .healthy, .tcpFallback:
            return false
        }
    }
}

// Evaluates Tsubasa link quality with saturation awareness, window-scoped FEC delta,
// idle staleness protection, and hysteresis so Speedtest bursts never cause false alerts.
public struct LinkHealthEvaluator: Sendable, Equatable {
    public static let mildLossThreshold: Double = 0.05
    public static let degradedEnterThreshold: Double = 0.15
    public static let degradedExitThreshold: Double = 0.08
    public static let requiredConsecutiveDegradedSamples: Int = 3
    public static let maxIdleDegradedPolls: Int = 6

    private var consecutiveHighLossSamples: Int = 0
    private var isSustainedLossDegraded: Bool = false
    private var consecutiveIdlePollsWhileDegraded: Int = 0
    private var lastFECDelivered: UInt64?
    private var lastFECRecovered: UInt64?

    public init() {}

    public mutating func reset() {
        consecutiveHighLossSamples = 0
        isSustainedLossDegraded = false
        consecutiveIdlePollsWhileDegraded = 0
        lastFECDelivered = nil
        lastFECRecovered = nil
    }

    public mutating func evaluate(
        _ telemetry: TsubasaOutboundTelemetry?,
        hasTrafficProgress: Bool = true
    ) -> LinkHealthStatus {
        guard let telemetry, !telemetry.quiesced else {
            reset()
            return .healthy
        }

        let transport = telemetry.activeTransport
        if transport == "tcp" || transport == "tcp_tls" || transport == "anytls" {
            consecutiveHighLossSamples = 0
            isSustainedLossDegraded = false
            consecutiveIdlePollsWhileDegraded = 0
            updateFECBaseline(telemetry)
            return .tcpFallback
        }

        let effectiveLoss = effectiveWindowLoss(for: telemetry)
        let isPressed = telemetry.isBandwidthPressed

        // During bandwidth saturation (e.g. Speedtest), BBR probing intentionally
        // encounters queue drops that the reliable stream layer retransmits.
        if isPressed {
            consecutiveHighLossSamples = 0
            isSustainedLossDegraded = false
            consecutiveIdlePollsWhileDegraded = 0
            if effectiveLoss >= Self.mildLossThreshold {
                return .mildLoss(rate: effectiveLoss)
            }
            return .healthy
        }

        // Upstream cc.Estimator decays loss only when new ACK reports arrive.
        // Without fresh packet/byte progress (even if keepalive sockets keep activeConnections > 0),
        // never re-count a frozen post-Speedtest peak across consecutive polls.
        if !hasTrafficProgress {
            if isSustainedLossDegraded {
                consecutiveIdlePollsWhileDegraded += 1
                if consecutiveIdlePollsWhileDegraded >= Self.maxIdleDegradedPolls {
                    isSustainedLossDegraded = false
                    consecutiveHighLossSamples = 0
                    consecutiveIdlePollsWhileDegraded = 0
                    return .healthy
                }
                return .degradedLoss(rate: effectiveLoss)
            }
            consecutiveHighLossSamples = 0
            return .healthy
        }

        consecutiveIdlePollsWhileDegraded = 0

        if isSustainedLossDegraded {
            if effectiveLoss < Self.degradedExitThreshold {
                isSustainedLossDegraded = false
                consecutiveHighLossSamples = 0
            } else {
                return .degradedLoss(rate: effectiveLoss)
            }
        } else if effectiveLoss >= Self.degradedEnterThreshold {
            consecutiveHighLossSamples += 1
            if consecutiveHighLossSamples >= Self.requiredConsecutiveDegradedSamples {
                isSustainedLossDegraded = true
                return .degradedLoss(rate: effectiveLoss)
            }
        } else {
            consecutiveHighLossSamples = 0
        }

        if effectiveLoss >= Self.mildLossThreshold {
            return .mildLoss(rate: effectiveLoss)
        }
        return .healthy
    }

    // Use only the current polling window's FEC delta so historical cumulative datagram
    // recoveries never mask fresh TCP stream packet loss.
    private mutating func effectiveWindowLoss(for telemetry: TsubasaOutboundTelemetry) -> Double {
        let rawLoss = max(0, telemetry.lossRate)
        defer { updateFECBaseline(telemetry) }

        guard telemetry.fecEnabled,
              let prevDelivered = lastFECDelivered,
              let prevRecovered = lastFECRecovered,
              telemetry.fecDelivered > prevDelivered,
              telemetry.fecRecovered >= prevRecovered
        else {
            return rawLoss
        }

        let deltaDelivered = telemetry.fecDelivered - prevDelivered
        let deltaRecovered = telemetry.fecRecovered - prevRecovered
        let windowRepairShare = Double(deltaRecovered) / Double(deltaDelivered)
        return max(0, rawLoss - windowRepairShare)
    }

    private mutating func updateFECBaseline(_ telemetry: TsubasaOutboundTelemetry) {
        guard telemetry.fecEnabled else {
            lastFECDelivered = nil
            lastFECRecovered = nil
            return
        }
        lastFECDelivered = telemetry.fecDelivered
        lastFECRecovered = telemetry.fecRecovered
    }
}
