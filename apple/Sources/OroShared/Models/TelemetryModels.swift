import Foundation

public enum ConnectionLifecycleState: String, Codable, Sendable, Equatable {
    case disconnected
    case authorizing
    case connecting
    case connected
    case degraded
    case disconnecting
    case recovering
}

public enum LatencyTier: Sendable, Equatable {
    case good
    case fair
    case poor
    case timeout

    public static func classify(_ delayMS: Int?) -> LatencyTier {
        guard let ms = delayMS, ms > 0 else { return .timeout }
        if ms < 120 { return .good }
        if ms < 300 { return .fair }
        return .poor
    }
}

public struct MemoryStatsSnapshot: Codable, Sendable, Equatable {
    public let processFootprint: UInt64
    public let availableMemory: UInt64
    public let heapAlloc: UInt64
    public let heapInuse: UInt64
    public let heapIdle: UInt64
    public let heapReleased: UInt64
    public let numGoroutine: Int

    enum CodingKeys: String, CodingKey {
        case processFootprint = "process_footprint"
        case availableMemory = "available_memory"
        case heapAlloc = "heap_alloc"
        case heapInuse = "heap_inuse"
        case heapIdle = "heap_idle"
        case heapReleased = "heap_released"
        case numGoroutine = "num_goroutine"
    }

    public init(
        processFootprint: UInt64 = 0,
        availableMemory: UInt64 = 0,
        heapAlloc: UInt64 = 0,
        heapInuse: UInt64 = 0,
        heapIdle: UInt64 = 0,
        heapReleased: UInt64 = 0,
        numGoroutine: Int = 0
    ) {
        self.processFootprint = processFootprint
        self.availableMemory = availableMemory
        self.heapAlloc = heapAlloc
        self.heapInuse = heapInuse
        self.heapIdle = heapIdle
        self.heapReleased = heapReleased
        self.numGoroutine = numGoroutine
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        processFootprint = try container.decodeIfPresent(UInt64.self, forKey: .processFootprint) ?? 0
        availableMemory = try container.decodeIfPresent(UInt64.self, forKey: .availableMemory) ?? 0
        heapAlloc = try container.decodeIfPresent(UInt64.self, forKey: .heapAlloc) ?? 0
        heapInuse = try container.decodeIfPresent(UInt64.self, forKey: .heapInuse) ?? 0
        heapIdle = try container.decodeIfPresent(UInt64.self, forKey: .heapIdle) ?? 0
        heapReleased = try container.decodeIfPresent(UInt64.self, forKey: .heapReleased) ?? 0
        numGoroutine = try container.decodeIfPresent(Int.self, forKey: .numGoroutine) ?? 0
    }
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
    public let fecEnabled: Bool
    public let harqEnabled: Bool
    public let fecDelivered: UInt64
    public let fecRecovered: UInt64
    public let fecRepairRate: Double
    public let maxWire: Int
    public let bytesUp: UInt64
    public let bytesDown: UInt64
    public let secured: Bool
    public let activeServer: String
    public let quiesceCount: UInt64
    public let fallbackCount: UInt64
    public let paths: [TsubasaPathTelemetry]?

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
        case fecEnabled = "fec_enabled"
        case harqEnabled = "harq_enabled"
        case fecDelivered = "fec_delivered"
        case fecRecovered = "fec_recovered"
        case fecRepairRate = "fec_repair_rate"
        case maxWire = "max_wire"
        case bytesUp = "bytes_up"
        case bytesDown = "bytes_down"
        case secured
        case activeServer = "active_server"
        case quiesceCount = "quiesce_count"
        case fallbackCount = "fallback_count"
        case paths
    }

    public var isDegraded: Bool {
        if activeTransport == "tcp" || activeTransport == "tcp_tls" {
            return true
        }
        return lossRate > 0.05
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
}

public struct TsubasaTelemetryEnvelope: Codable, Sendable, Equatable {
    public let outbounds: [TsubasaOutboundTelemetry]

    public init(outbounds: [TsubasaOutboundTelemetry] = []) {
        self.outbounds = outbounds
    }
}

public struct CoreStatusSnapshot: Codable, Sendable, Equatable {
    public let mode: String
    public let uploadTotal: Int64
    public let downloadTotal: Int64
    public let activeConnections: Int
    public let selectedDefault: String?
    public let memory: MemoryStatsSnapshot
    public let tsubasa: TsubasaTelemetryEnvelope?

    enum CodingKeys: String, CodingKey {
        case mode
        case uploadTotal = "upload_total"
        case downloadTotal = "download_total"
        case activeConnections = "active_connections"
        case selectedDefault = "selected_default"
        case memory
        case plugins
        case tsubasa
    }

    private struct DynamicCodingKey: CodingKey {
        var stringValue: String
        var intValue: Int?

        init?(stringValue: String) {
            self.stringValue = stringValue
        }

        init?(intValue: Int) {
            self.intValue = intValue
            stringValue = "\(intValue)"
        }
    }

    public init(
        mode: String = "Rule",
        uploadTotal: Int64 = 0,
        downloadTotal: Int64 = 0,
        activeConnections: Int = 0,
        selectedDefault: String? = nil,
        memory: MemoryStatsSnapshot = MemoryStatsSnapshot(),
        tsubasa: TsubasaTelemetryEnvelope? = nil
    ) {
        self.mode = mode
        self.uploadTotal = uploadTotal
        self.downloadTotal = downloadTotal
        self.activeConnections = activeConnections
        self.selectedDefault = selectedDefault
        self.memory = memory
        self.tsubasa = tsubasa
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        mode = try container.decodeIfPresent(String.self, forKey: .mode) ?? "Rule"
        uploadTotal = try container.decodeIfPresent(Int64.self, forKey: .uploadTotal) ?? 0
        downloadTotal = try container.decodeIfPresent(Int64.self, forKey: .downloadTotal) ?? 0
        activeConnections = try container.decodeIfPresent(Int.self, forKey: .activeConnections) ?? 0
        selectedDefault = try container.decodeIfPresent(String.self, forKey: .selectedDefault)
        memory = try container.decodeIfPresent(MemoryStatsSnapshot.self, forKey: .memory) ?? MemoryStatsSnapshot()

        // Decode known plugin telemetry entries tolerantly so additional plugins never break decoding.
        var decodedTsubasa = try container.decodeIfPresent(TsubasaTelemetryEnvelope.self, forKey: .tsubasa)
        if decodedTsubasa == nil,
           let pluginsContainer = try? container.nestedContainer(keyedBy: DynamicCodingKey.self, forKey: .plugins),
           let key = DynamicCodingKey(stringValue: "tsubasa")
        {
            decodedTsubasa = try? pluginsContainer.decode(TsubasaTelemetryEnvelope.self, forKey: key)
        }
        tsubasa = decodedTsubasa
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(mode, forKey: .mode)
        try container.encode(uploadTotal, forKey: .uploadTotal)
        try container.encode(downloadTotal, forKey: .downloadTotal)
        try container.encode(activeConnections, forKey: .activeConnections)
        try container.encodeIfPresent(selectedDefault, forKey: .selectedDefault)
        try container.encode(memory, forKey: .memory)
        try container.encodeIfPresent(tsubasa, forKey: .tsubasa)
    }

    public var primaryTsubasaTelemetry: TsubasaOutboundTelemetry? {
        guard let list = tsubasa?.outbounds, !list.isEmpty else { return nil }
        if let selectedDefault, let match = list.first(where: { $0.tag == selectedDefault }) {
            return match
        }
        return list.first(where: { !$0.quiesced }) ?? list.first
    }
}

public struct GroupSnapshotInfo: Codable, Sendable, Equatable, Identifiable {
    public let tag: String
    public let type: String
    public let displayType: String
    public let now: String
    public let all: [String]
    public let udp: Bool
    public let strategy: String?
    public let delayMS: UInt16?
    public let delays: [String: UInt16]?

    public var id: String {
        tag
    }

    enum CodingKeys: String, CodingKey {
        case tag
        case type
        case displayType = "display_type"
        case now
        case all
        case udp
        case strategy
        case delayMS = "delay_ms"
        case delays
    }

    public init(
        tag: String,
        type: String,
        displayType: String,
        now: String,
        all: [String],
        udp: Bool = true,
        strategy: String? = nil,
        delayMS: UInt16? = nil,
        delays: [String: UInt16]? = nil
    ) {
        self.tag = tag
        self.type = type
        self.displayType = displayType
        self.now = now
        self.all = all
        self.udp = udp
        self.strategy = strategy
        self.delayMS = delayMS
        self.delays = delays
    }
}

public struct GroupsSnapshotEnvelope: Codable, Sendable, Equatable {
    public let groups: [GroupSnapshotInfo]

    public init(groups: [GroupSnapshotInfo] = []) {
        self.groups = groups
    }
}

public struct ConnectionItem: Codable, Sendable, Equatable, Identifiable {
    public let id: String
    public let network: String
    public let inbound: String
    public let host: String
    public let sourceIP: String
    public let sourcePort: UInt16
    public let destinationIP: String
    public let destinationPort: UInt16
    public let upload: Int64
    public let download: Int64
    public let start: String
    public let chains: [String]
    public let rule: String

    enum CodingKeys: String, CodingKey {
        case id
        case network
        case inbound
        case host
        case sourceIP = "source_ip"
        case sourcePort = "source_port"
        case destinationIP = "destination_ip"
        case destinationPort = "destination_port"
        case upload
        case download
        case start
        case chains
        case rule
    }

    public var displayTarget: String {
        let targetHost = host.isEmpty ? destinationIP : host
        return destinationPort > 0 ? "\(targetHost):\(destinationPort)" : targetHost
    }

    public var primaryOutbound: String {
        chains.last ?? OroConstants.outboundDirect
    }
}

public struct ConnectionsSnapshotEnvelope: Codable, Sendable, Equatable {
    public let uploadTotal: Int64
    public let downloadTotal: Int64
    public let totalCount: Int
    public let truncated: Bool
    public let connections: [ConnectionItem]

    enum CodingKeys: String, CodingKey {
        case uploadTotal = "upload_total"
        case downloadTotal = "download_total"
        case totalCount = "total_count"
        case truncated
        case connections
    }

    public init(
        uploadTotal: Int64 = 0,
        downloadTotal: Int64 = 0,
        totalCount: Int = 0,
        truncated: Bool = false,
        connections: [ConnectionItem] = []
    ) {
        self.uploadTotal = uploadTotal
        self.downloadTotal = downloadTotal
        self.totalCount = totalCount
        self.truncated = truncated
        self.connections = connections
    }
}

public struct TrafficSample: Sendable, Equatable, Identifiable {
    public let id: UUID
    public let timestamp: Date
    public let uploadBytesPerSec: Double
    public let downloadBytesPerSec: Double

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        uploadBytesPerSec: Double,
        downloadBytesPerSec: Double
    ) {
        self.id = id
        self.timestamp = timestamp
        self.uploadBytesPerSec = max(0, uploadBytesPerSec)
        self.downloadBytesPerSec = max(0, downloadBytesPerSec)
    }
}

public struct RulesetRecord: Codable, Sendable, Equatable, Identifiable {
    public let tag: String
    public let path: String
    public let url: String
    public let origin: String
    public let sha256: String
    public let etag: String?
    public let size: Int64
    public let updatedAt: Date
    public let lastAttemptAt: Date?
    public let lastError: String?

    public var id: String {
        tag
    }

    enum CodingKeys: String, CodingKey {
        case tag
        case path
        case url
        case origin
        case sha256
        case etag
        case size
        case updatedAt = "updated_at"
        case lastAttemptAt = "last_attempt_at"
        case lastError = "last_error"
    }
}

public enum ByteRateFormatter {
    public static func formatRate(_ bytesPerSecond: Double) -> String {
        let clamped = max(0, bytesPerSecond)
        let units = ["B/s", "KiB/s", "MiB/s", "GiB/s"]
        var value = clamped
        var idx = 0
        while value >= 1024, idx < units.count - 1 {
            value /= 1024
            idx += 1
        }
        if idx == 0 {
            return "\(Int(value)) \(units[idx])"
        }
        return String(format: "%.1f %@", value, units[idx])
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1024, idx < units.count - 1 {
            value /= 1024
            idx += 1
        }
        if idx == 0 {
            return "\(bytes) B"
        }
        return String(format: "%.1f %@", value, units[idx])
    }
}
