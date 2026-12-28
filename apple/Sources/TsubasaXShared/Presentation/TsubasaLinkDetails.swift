import Foundation

public enum TsubasaFallbackState: Sendable, Equatable {
    case native
    case anyTLSFallback
    case anyTLSOnly

    public var title: String {
        switch self {
        case .native:
            return "Tsubasa 原生"
        case .anyTLSFallback:
            return "已回退 AnyTLS"
        case .anyTLSOnly:
            return "AnyTLS"
        }
    }
}

public struct TsubasaLinkDetails: Sendable, Equatable {
    public let paths: [TsubasaPathTelemetry]
    public let hops: [TsubasaHopTelemetry]
    public let bandwidthMbps: Double?
    public let sizeWindow: ClosedRange<Int>?
    public let maxWire: Int?
    public let fecEnabled: Bool
    public let harqEnabled: Bool
    public let fecRecoveryRate: Double?
    public let fecRecovered: UInt64
    public let fallbackState: TsubasaFallbackState
    public let fallbackCount: UInt64
    public let http3DowngradeCount: UInt64
    public let openStreams: Int
    public let scorePoints: Int?
    public let scorecard: String
    public let scorecardUpdatedAt: String
    public let lookCutSites: [String]

    public init(telemetry: TsubasaOutboundTelemetry) {
        paths = (telemetry.paths ?? []).sorted { $0.id < $1.id }
        hops = (telemetry.hops ?? []).sorted { $0.hop < $1.hop }
        bandwidthMbps = telemetry.btlBwMbps > 0 ? telemetry.btlBwMbps : nil
        sizeWindow = TsubasaOutboundTelemetry.activeSizeWindow(lo: telemetry.windowLo, hi: telemetry.windowHi)
        maxWire = telemetry.maxWire > 0 ? telemetry.maxWire : nil
        fecEnabled = telemetry.fecEnabled
        harqEnabled = telemetry.harqEnabled
        fecRecoveryRate = telemetry.fecEnabled && telemetry.fecDelivered > 0 ? telemetry.fecRepairRate : nil
        fecRecovered = telemetry.fecRecovered
        fallbackState = Self.resolveFallbackState(telemetry)
        fallbackCount = telemetry.fallbackCount
        http3DowngradeCount = telemetry.http3DowngradeCount
        openStreams = telemetry.openStreams
        scorePoints = telemetry.scoreAvailable ? telemetry.scorePoints : nil
        scorecard = telemetry.scorecard.trimmingCharacters(in: .whitespacesAndNewlines)
        scorecardUpdatedAt = telemetry.scorecardUpdatedAt.trimmingCharacters(in: .whitespacesAndNewlines)
        lookCutSites = Self.normalizeCutSites(telemetry.lookCutSites)
    }

    public var hasScorecardInfo: Bool {
        scorePoints != nil || !scorecard.isEmpty
    }

    public var hasLookCutSites: Bool {
        !lookCutSites.isEmpty
    }

    public var activePathCount: Int {
        paths.lazy.filter { $0.state == .active }.count
    }

    public var hasMultiplePaths: Bool {
        paths.count > 1
    }

    public var hasRelayChain: Bool {
        hops.contains { $0.hop > 0 }
    }

    // core/outbound/tsubasa/telemetry.go sets fallback_active when an auto node is served by AnyTLS;
    // keep the active_transport heuristic for older cores that do not emit fallback_active yet.
    static func resolveFallbackState(_ telemetry: TsubasaOutboundTelemetry) -> TsubasaFallbackState {
        if telemetry.fallbackActive {
            return .anyTLSFallback
        }
        let active = telemetry.activeTransport.lowercased()
        let mode = telemetry.channelMode.lowercased()
        guard active == "anytls" || mode == "anytls" else { return .native }
        return telemetry.transport.lowercased() == "tcp" ? .anyTLSOnly : .anyTLSFallback
    }

    private static func normalizeCutSites(_ sites: [String]?) -> [String] {
        guard let sites, !sites.isEmpty else { return [] }
        var seen = Set<String>()
        var result: [String] = []
        result.reserveCapacity(sites.count)
        for site in sites {
            let trimmed = site.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty, seen.insert(trimmed).inserted {
                result.append(trimmed)
            }
        }
        return result
    }
}

public enum TsubasaTelemetryFormatter {
    public static let placeholder = "—"

    public static func rtt(_ milliseconds: Double) -> String {
        guard milliseconds > 0 else { return placeholder }
        if milliseconds < 10 {
            return String(format: "%.1f ms", milliseconds)
        }
        return String(format: "%.0f ms", milliseconds)
    }

    public static func percent(_ rate: Double?) -> String {
        guard let rate, rate.isFinite else { return placeholder }
        return String(format: "%.1f%%", max(0, rate) * 100)
    }

    public static func bandwidth(_ mbps: Double?) -> String {
        guard let mbps, mbps > 0, mbps.isFinite else { return placeholder }
        if mbps < 1 {
            return String(format: "%.0f Kbps", mbps * 1000)
        }
        if mbps < 100 {
            return String(format: "%.1f Mbps", mbps)
        }
        return String(format: "%.0f Mbps", mbps)
    }

    public static func sizeWindow(_ window: ClosedRange<Int>?) -> String {
        guard let window else { return "无" }
        return "\(window.lowerBound)–\(window.upperBound) B"
    }

    public static func wireSize(_ bytes: Int?) -> String {
        guard let bytes, bytes > 0 else { return placeholder }
        return "\(bytes) B"
    }

    public static func pathStateTitle(_ state: TsubasaPathState) -> String {
        switch state {
        case .active:
            return "活跃"
        case .standby:
            return "备选"
        case .dead:
            return "断连"
        }
    }

    public static func pathStateSymbol(_ state: TsubasaPathState) -> String {
        switch state {
        case .active:
            return "circle.fill"
        case .standby:
            return "circle.dashed"
        case .dead:
            return "xmark.circle"
        }
    }

    private static let scorecardLogger = TsubasaXLogging.logger(category: "Telemetry")

    public static func score(_ points: Int?) -> String {
        guard let points else { return placeholder }
        return "\(points)/100"
    }

    public static func scorecardUpdatedTime(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let standard = ISO8601DateFormatter()
        standard.formatOptions = [.withInternetDateTime]
        if let date = fractional.date(from: trimmed) ?? standard.date(from: trimmed) {
            return date.formatted(date: .omitted, time: .standard)
        }
        let safeRaw = TsubasaXLogging.redactText(trimmed)
        scorecardLogger.warning("event=scorecard_timestamp_parse_failed raw=\(safeRaw, privacy: .public)")
        return trimmed
    }
}
