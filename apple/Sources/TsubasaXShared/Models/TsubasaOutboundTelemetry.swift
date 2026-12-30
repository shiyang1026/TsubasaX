import Foundation

public enum TsubasaPathState: String, Sendable, Equatable {
    case active
    case standby
    case dead
}

public struct TsubasaPathTelemetry: Codable, Sendable, Equatable {
    public let id: UInt8
    public let active: Bool
    public let dead: Bool
    public let rttMS: Double
    public let lossRate: Double?
    public let known: Bool
    public let lossInRate: Double?
    public let inKnown: Bool?
    public let pressed: Bool?
    public let sent: UInt64
    public let received: UInt64

    enum CodingKeys: String, CodingKey {
        case id
        case active
        case dead
        case rttMS = "rtt_ms"
        case lossRate = "loss_rate"
        case known
        case lossInRate = "loss_in_rate"
        case inKnown = "in_known"
        case pressed
        case sent
        case received
    }

    public var state: TsubasaPathState {
        if dead { return .dead }
        return active ? .active : .standby
    }

    public var knownOutboundLoss: Double? {
        known ? (lossRate ?? 0) : nil
    }

    public var knownInboundLoss: Double? {
        inKnown == true ? (lossInRate ?? 0) : nil
    }
}

public struct TsubasaHopTelemetry: Codable, Sendable, Equatable {
    public let hop: Int
    public let minRTTMS: Double
    public let lossRate: Double
    public let btlBwMbps: Double
    public let windowLo: Int
    public let windowHi: Int

    enum CodingKeys: String, CodingKey {
        case hop
        case minRTTMS = "min_rtt_ms"
        case lossRate = "loss_rate"
        case btlBwMbps = "btlbw_mbps"
        case windowLo = "window_lo"
        case windowHi = "window_hi"
    }

    public init(
        hop: Int,
        minRTTMS: Double = 0,
        lossRate: Double = 0,
        btlBwMbps: Double = 0,
        windowLo: Int = 0,
        windowHi: Int = 0
    ) {
        self.hop = hop
        self.minRTTMS = minRTTMS
        self.lossRate = lossRate
        self.btlBwMbps = btlBwMbps
        self.windowLo = windowLo
        self.windowHi = windowHi
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        hop = try container.decode(Int.self, forKey: .hop)
        minRTTMS = try container.decodeIfPresent(Double.self, forKey: .minRTTMS) ?? 0
        lossRate = try container.decodeIfPresent(Double.self, forKey: .lossRate) ?? 0
        btlBwMbps = try container.decodeIfPresent(Double.self, forKey: .btlBwMbps) ?? 0
        windowLo = try container.decodeIfPresent(Int.self, forKey: .windowLo) ?? 0
        windowHi = try container.decodeIfPresent(Int.self, forKey: .windowHi) ?? 0
    }

    public var sizeWindow: ClosedRange<Int>? {
        TsubasaOutboundTelemetry.activeSizeWindow(lo: windowLo, hi: windowHi)
    }
}

public struct TsubasaOutboundTelemetry: Codable, Sendable, Equatable {
    public let tag: String
    public let channelMode: String
    public let transport: String
    public let activeTransport: String
    public let quiesced: Bool
    public let activeConnections: Int64
    public let openStreams: Int
    public let streamsAvailable: Bool
    public let datagramsAvailable: Bool
    public let rttMS: Double
    public let minRTTMS: Double
    public let btlBwMbps: Double
    public let lossRate: Double
    public let lossInRate: Double?
    public let fecEnabled: Bool
    public let harqEnabled: Bool
    public let fecDelivered: UInt64
    public let fecRecovered: UInt64
    public let fecRepairRate: Double
    public let maxWire: Int
    public let windowLo: Int
    public let windowHi: Int
    public let bytesUp: UInt64
    public let bytesDown: UInt64
    public let secured: Bool
    public let activeServer: String
    public let quiesceCount: UInt64
    public let fallbackCount: UInt64
    public let fallbackActive: Bool
    public let http3DowngradeCount: UInt64
    public let scorePoints: Int
    public let scoreAvailable: Bool
    public let scorecard: String
    public let scorecardUpdatedAt: String
    public let lookCutSites: [String]?
    public let paths: [TsubasaPathTelemetry]?
    public let hops: [TsubasaHopTelemetry]?

    enum CodingKeys: String, CodingKey {
        case tag
        case channelMode = "channel_mode"
        case transport
        case activeTransport = "active_transport"
        case quiesced
        case activeConnections = "active_connections"
        case openStreams = "open_streams"
        case streamsAvailable = "streams_available"
        case datagramsAvailable = "datagrams_available"
        case rttMS = "rtt_ms"
        case minRTTMS = "min_rtt_ms"
        case btlBwMbps = "btlbw_mbps"
        case lossRate = "loss_rate"
        case lossInRate = "loss_in_rate"
        case fecEnabled = "fec_enabled"
        case harqEnabled = "harq_enabled"
        case fecDelivered = "fec_delivered"
        case fecRecovered = "fec_recovered"
        case fecRepairRate = "fec_repair_rate"
        case maxWire = "max_wire"
        case windowLo = "window_lo"
        case windowHi = "window_hi"
        case bytesUp = "bytes_up"
        case bytesDown = "bytes_down"
        case secured
        case activeServer = "active_server"
        case quiesceCount = "quiesce_count"
        case fallbackCount = "fallback_count"
        case fallbackActive = "fallback_active"
        case http3DowngradeCount = "http3_downgrade_count"
        case scorePoints = "score_points"
        case scoreAvailable = "score_available"
        case scorecard
        case scorecardUpdatedAt = "scorecard_updated_at"
        case lookCutSites = "look_cut_sites"
        case paths
        case hops
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        tag = try container.decode(String.self, forKey: .tag)
        channelMode = try container.decode(String.self, forKey: .channelMode)
        transport = try container.decode(String.self, forKey: .transport)
        activeTransport = try container.decode(String.self, forKey: .activeTransport)
        quiesced = try container.decode(Bool.self, forKey: .quiesced)
        activeConnections = try container.decode(Int64.self, forKey: .activeConnections)
        openStreams = try container.decode(Int.self, forKey: .openStreams)
        streamsAvailable = try container.decode(Bool.self, forKey: .streamsAvailable)
        datagramsAvailable = try container.decode(Bool.self, forKey: .datagramsAvailable)
        rttMS = try container.decode(Double.self, forKey: .rttMS)
        minRTTMS = try container.decode(Double.self, forKey: .minRTTMS)
        btlBwMbps = try container.decode(Double.self, forKey: .btlBwMbps)
        lossRate = try container.decode(Double.self, forKey: .lossRate)
        lossInRate = try container.decodeIfPresent(Double.self, forKey: .lossInRate)
        fecEnabled = try container.decode(Bool.self, forKey: .fecEnabled)
        harqEnabled = try container.decode(Bool.self, forKey: .harqEnabled)
        fecDelivered = try container.decode(UInt64.self, forKey: .fecDelivered)
        fecRecovered = try container.decode(UInt64.self, forKey: .fecRecovered)
        fecRepairRate = try container.decode(Double.self, forKey: .fecRepairRate)
        maxWire = try container.decode(Int.self, forKey: .maxWire)
        // Fields added after the initial telemetry schema stay optional so older cores and persisted snapshots decode.
        windowLo = try container.decodeIfPresent(Int.self, forKey: .windowLo) ?? 0
        windowHi = try container.decodeIfPresent(Int.self, forKey: .windowHi) ?? 0
        bytesUp = try container.decode(UInt64.self, forKey: .bytesUp)
        bytesDown = try container.decode(UInt64.self, forKey: .bytesDown)
        secured = try container.decode(Bool.self, forKey: .secured)
        activeServer = try container.decode(String.self, forKey: .activeServer)
        quiesceCount = try container.decode(UInt64.self, forKey: .quiesceCount)
        fallbackCount = try container.decode(UInt64.self, forKey: .fallbackCount)
        fallbackActive = try container.decodeIfPresent(Bool.self, forKey: .fallbackActive) ?? false
        http3DowngradeCount = try container.decodeIfPresent(UInt64.self, forKey: .http3DowngradeCount) ?? 0
        scorePoints = try container.decodeIfPresent(Int.self, forKey: .scorePoints) ?? 0
        scoreAvailable = try container.decodeIfPresent(Bool.self, forKey: .scoreAvailable) ?? false
        scorecard = try container.decodeIfPresent(String.self, forKey: .scorecard) ?? ""
        scorecardUpdatedAt = try container.decodeIfPresent(String.self, forKey: .scorecardUpdatedAt) ?? ""
        lookCutSites = try container.decodeIfPresent([String].self, forKey: .lookCutSites)
        paths = try container.decodeIfPresent([TsubasaPathTelemetry].self, forKey: .paths)
        hops = try container.decodeIfPresent([TsubasaHopTelemetry].self, forKey: .hops)
    }

    public var isBandwidthPressed: Bool {
        primaryActivePath?.pressed == true
    }

    public var primaryActivePath: TsubasaPathTelemetry? {
        guard let paths, !paths.isEmpty else { return nil }
        var best: TsubasaPathTelemetry?
        for path in paths where path.active {
            guard let current = best else {
                best = path
                continue
            }
            if path.known, !current.known || (path.lossRate ?? 0) > (current.lossRate ?? 0) {
                best = path
            }
        }
        return best
    }

    // Mirrors tsubasa sizing.Window.active(): an inclusive forbidden wire-length range, zero or inverted means none.
    static func activeSizeWindow(lo: Int, hi: Int) -> ClosedRange<Int>? {
        guard hi > 0, hi >= lo else { return nil }
        return max(0, lo)...hi
    }
}

public struct TsubasaTelemetryEnvelope: Codable, Sendable, Equatable {
    public let outbounds: [TsubasaOutboundTelemetry]

    public init(outbounds: [TsubasaOutboundTelemetry] = []) {
        self.outbounds = outbounds
    }
}
