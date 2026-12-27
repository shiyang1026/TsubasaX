import Foundation

public enum ConnectionLifecycleState: String, Codable, Sendable, Equatable, Hashable {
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

public struct CoreStatusSnapshot: Codable, Sendable, Equatable {
    public let mode: String
    public let uploadTotal: Int64
    public let downloadTotal: Int64
    public let activeConnections: Int
    public let selectedDefault: String?
    public let memory: MemoryStatsSnapshot
    public let tsubasa: TsubasaTelemetryEnvelope?
    public let trafficHistory: TrafficHistorySnapshot?

    enum CodingKeys: String, CodingKey {
        case mode
        case uploadTotal = "upload_total"
        case downloadTotal = "download_total"
        case activeConnections = "active_connections"
        case selectedDefault = "selected_default"
        case memory
        case plugins
        case tsubasa
        case trafficHistory = "traffic_history"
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
        tsubasa: TsubasaTelemetryEnvelope? = nil,
        trafficHistory: TrafficHistorySnapshot? = nil
    ) {
        self.mode = mode
        self.uploadTotal = uploadTotal
        self.downloadTotal = downloadTotal
        self.activeConnections = activeConnections
        self.selectedDefault = selectedDefault
        self.memory = memory
        self.tsubasa = tsubasa
        self.trafficHistory = trafficHistory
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
        trafficHistory = try container.decodeIfPresent(TrafficHistorySnapshot.self, forKey: .trafficHistory)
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
        try container.encodeIfPresent(trafficHistory, forKey: .trafficHistory)
    }

    public func withoutTrafficHistory() -> CoreStatusSnapshot {
        guard trafficHistory != nil else { return self }
        return CoreStatusSnapshot(
            mode: mode,
            uploadTotal: uploadTotal,
            downloadTotal: downloadTotal,
            activeConnections: activeConnections,
            selectedDefault: selectedDefault,
            memory: memory,
            tsubasa: tsubasa,
            trafficHistory: nil
        )
    }

    public var primaryTsubasaTelemetry: TsubasaOutboundTelemetry? {
        guard let list = tsubasa?.outbounds, !list.isEmpty else { return nil }
        if let selectedDefault {
            let normalizedSelected = OutboundDisplayName.logicalTag(for: selectedDefault)
            if let match = list.first(where: { OutboundDisplayName.logicalTag(for: $0.tag) == normalizedSelected }) {
                return match
            }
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
    public let process: String
    public let processPath: String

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
        case process
        case processPath = "process_path"
    }

    public init(
        id: String,
        network: String = "",
        inbound: String = "",
        host: String = "",
        sourceIP: String = "",
        sourcePort: UInt16 = 0,
        destinationIP: String = "",
        destinationPort: UInt16 = 0,
        upload: Int64 = 0,
        download: Int64 = 0,
        start: String = "",
        chains: [String] = [],
        rule: String = "",
        process: String = "",
        processPath: String = ""
    ) {
        self.id = id
        self.network = network
        self.inbound = inbound
        self.host = host
        self.sourceIP = sourceIP
        self.sourcePort = sourcePort
        self.destinationIP = destinationIP
        self.destinationPort = destinationPort
        self.upload = upload
        self.download = download
        self.start = start
        self.chains = chains
        self.rule = rule
        self.process = process
        self.processPath = processPath
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decode(String.self, forKey: .id)
        network = try c.decodeIfPresent(String.self, forKey: .network) ?? ""
        inbound = try c.decodeIfPresent(String.self, forKey: .inbound) ?? ""
        host = try c.decodeIfPresent(String.self, forKey: .host) ?? ""
        sourceIP = try c.decodeIfPresent(String.self, forKey: .sourceIP) ?? ""
        sourcePort = try c.decodeIfPresent(UInt16.self, forKey: .sourcePort) ?? 0
        destinationIP = try c.decodeIfPresent(String.self, forKey: .destinationIP) ?? ""
        destinationPort = try c.decodeIfPresent(UInt16.self, forKey: .destinationPort) ?? 0
        upload = try c.decodeIfPresent(Int64.self, forKey: .upload) ?? 0
        download = try c.decodeIfPresent(Int64.self, forKey: .download) ?? 0
        start = try c.decodeIfPresent(String.self, forKey: .start) ?? ""
        chains = try c.decodeIfPresent([String].self, forKey: .chains) ?? []
        rule = try c.decodeIfPresent(String.self, forKey: .rule) ?? ""
        process = try c.decodeIfPresent(String.self, forKey: .process) ?? ""
        processPath = try c.decodeIfPresent(String.self, forKey: .processPath) ?? ""
    }

    public var displayTarget: String {
        let targetHost = host.isEmpty ? destinationIP : host
        return destinationPort > 0 ? "\(targetHost):\(destinationPort)" : targetHost
    }

    public var primaryOutbound: String {
        chains.last ?? TsubasaXConstants.outboundDirect
    }

    public var displayProcess: String {
        ConnectionGrouping.normalizeProcessName(process, processPath: processPath)
    }

    public var isDirect: Bool {
        let lower = primaryOutbound.lowercased()
        return lower == "direct" || lower == "国内直连"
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
