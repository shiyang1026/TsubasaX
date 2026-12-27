import Foundation

public struct ConnectionGroupRecord: Sendable, Equatable, Identifiable {
    public let id: String
    public let processName: String
    public let processPath: String
    public let target: String
    public let outbound: String
    public let rule: String
    public let network: String
    public let upload: UInt64
    public let download: UInt64
    public let uploadRate: UInt64
    public let downloadRate: UInt64
    public let isDirect: Bool

    public init(
        id: String,
        processName: String,
        processPath: String = "",
        target: String = "",
        outbound: String = "",
        rule: String = "",
        network: String = "",
        upload: UInt64 = 0,
        download: UInt64 = 0,
        uploadRate: UInt64 = 0,
        downloadRate: UInt64 = 0,
        isDirect: Bool = false
    ) {
        self.id = id
        self.processName = processName
        self.processPath = processPath
        self.target = target
        self.outbound = outbound
        self.rule = rule
        self.network = network
        self.upload = upload
        self.download = download
        self.uploadRate = uploadRate
        self.downloadRate = downloadRate
        self.isDirect = isDirect
    }

    public var totalTraffic: UInt64 {
        download &+ upload
    }
}

public struct ProcessConnectionGroup: Sendable, Equatable, Identifiable {
    public let id: String
    public let processName: String
    public let processPath: String
    public let connectionIDs: [String]
    public let connectionCount: Int
    public let uploadTotal: UInt64
    public let downloadTotal: UInt64
    public let uploadRate: UInt64
    public let downloadRate: UInt64
    public let primaryOutboundSummary: String
    public let primaryRuleSummary: String
    public let isAllDirect: Bool

    public var totalTraffic: UInt64 {
        downloadTotal &+ uploadTotal
    }

    public var totalRate: UInt64 {
        downloadRate &+ uploadRate
    }
}

public enum ConnectionGroupSortKey: String, CaseIterable, Sendable, Equatable {
    case totalTraffic
    case download
    case connectionCount
    case processName
}

public struct ConnectionRateSample: Sendable, Equatable {
    public let uploadRate: UInt64
    public let downloadRate: UInt64

    public init(uploadRate: UInt64 = 0, downloadRate: UInt64 = 0) {
        self.uploadRate = uploadRate
        self.downloadRate = downloadRate
    }
}

public struct ConnectionTrafficCounter: Sendable, Equatable {
    public let id: String
    public let upload: UInt64
    public let download: UInt64

    public init(id: String, upload: UInt64, download: UInt64) {
        self.id = id
        self.upload = upload
        self.download = download
    }
}

public struct ConnectionRateTracker: Sendable, Equatable {
    private struct Counter: Equatable {
        let upload: UInt64
        let download: UInt64
    }

    private var previousCounters: [String: Counter] = [:]
    private var previousTimestamp: TimeInterval?

    public init() {}

    public mutating func update(
        samples: [ConnectionTrafficCounter],
        at timestamp: TimeInterval
    ) -> [String: ConnectionRateSample] {
        var nextCounters: [String: Counter] = [:]
        nextCounters.reserveCapacity(samples.count)
        var rates: [String: ConnectionRateSample] = [:]
        rates.reserveCapacity(samples.count)

        let elapsed = previousTimestamp.map { timestamp - $0 } ?? 0
        let validInterval = elapsed >= 0.05

        for item in samples {
            nextCounters[item.id] = Counter(upload: item.upload, download: item.download)
            if validInterval, let prev = previousCounters[item.id] {
                let dUp = item.upload >= prev.upload ? (item.upload - prev.upload) : 0
                let dDown = item.download >= prev.download ? (item.download - prev.download) : 0
                rates[item.id] = ConnectionRateSample(
                    uploadRate: UInt64(Double(dUp) / elapsed),
                    downloadRate: UInt64(Double(dDown) / elapsed)
                )
            } else {
                rates[item.id] = ConnectionRateSample()
            }
        }

        previousCounters = nextCounters
        previousTimestamp = timestamp
        return rates
    }

    public mutating func reset() {
        previousCounters = [:]
        previousTimestamp = nil
    }
}

public struct ConnectionFreezeSnapshot<Item: Identifiable & Sendable>: Sendable where Item.ID: Hashable & Sendable {
    public private(set) var isFrozen = false
    private var frozenOrder: [Item.ID] = []
    private var frozenItems: [Item.ID: Item] = [:]

    public init() {}

    public mutating func setFrozen(_ frozen: Bool, currentItems: [Item]) {
        guard frozen != isFrozen else { return }
        isFrozen = frozen
        if frozen {
            var seen = Set<Item.ID>()
            seen.reserveCapacity(currentItems.count)
            var order: [Item.ID] = []
            order.reserveCapacity(currentItems.count)
            for item in currentItems where seen.insert(item.id).inserted {
                order.append(item.id)
            }
            frozenOrder = order
            frozenItems = Dictionary(
                currentItems.map { ($0.id, $0) },
                uniquingKeysWith: { _, latest in latest }
            )
        } else {
            frozenOrder = []
            frozenItems = [:]
        }
    }

    public mutating func reset() {
        isFrozen = false
        frozenOrder = []
        frozenItems = [:]
    }

    // While frozen, keeps the captured row order stable so pointer hover does not cause row jumps,
    // while still refreshing live counters in place for rows that remain present.
    public func resolve(liveItems: [Item]) -> [Item] {
        guard isFrozen else { return liveItems }
        let liveByID = Dictionary(
            liveItems.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        return frozenOrder.compactMap { id in
            liveByID[id] ?? frozenItems[id]
        }
    }
}

public enum ConnectionGrouping {
    public static let unknownProcessName = "系统/其他"

    public static func normalizeProcessName(_ raw: String, processPath: String = "") -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmed.isEmpty, trimmed != "—", trimmed != "-" {
            return trimmed
        }
        var pathSlice = processPath.trimmingCharacters(in: .whitespacesAndNewlines)[...]
        while let lastChar = pathSlice.last, lastChar == "/" || lastChar == "\\" {
            pathSlice = pathSlice.dropLast()
        }
        if !pathSlice.isEmpty {
            let component: Substring = if let sepIdx = pathSlice.lastIndex(where: { $0 == "/" || $0 == "\\" }) {
                pathSlice[pathSlice.index(after: sepIdx)...]
            } else {
                pathSlice
            }
            if !component.isEmpty {
                return String(component)
            }
        }
        return unknownProcessName
    }

    public static func aggregate(
        records: [ConnectionGroupRecord],
        sortBy: ConnectionGroupSortKey = .totalTraffic,
        ascending: Bool = false
    ) -> [ProcessConnectionGroup] {
        guard !records.isEmpty else { return [] }
        var buckets: [String: [ConnectionGroupRecord]] = [:]
        var displayNames: [String: String] = [:]

        for record in records {
            let name = normalizeProcessName(record.processName, processPath: record.processPath)
            let key = name.lowercased()
            buckets[key, default: []].append(record)
            if displayNames[key] == nil {
                displayNames[key] = name
            }
        }

        let groups = buckets.map { key, items -> ProcessConnectionGroup in
            let processName = displayNames[key] ?? unknownProcessName
            let processPath = items.first(where: { !$0.processPath.isEmpty })?.processPath ?? ""
            var upTotal: UInt64 = 0
            var downTotal: UInt64 = 0
            var upRate: UInt64 = 0
            var downRate: UInt64 = 0
            var outboundCounts: [String: Int] = [:]
            var ruleCounts: [String: Int] = [:]
            var allDirect = true

            for item in items {
                upTotal &+= item.upload
                downTotal &+= item.download
                upRate &+= item.uploadRate
                downRate &+= item.downloadRate
                if !item.isDirect {
                    allDirect = false
                }
                let outbound = item.outbound.trimmingCharacters(in: .whitespacesAndNewlines)
                if !outbound.isEmpty {
                    outboundCounts[outbound, default: 0] += 1
                }
                let rule = item.rule.trimmingCharacters(in: .whitespacesAndNewlines)
                if !rule.isEmpty {
                    ruleCounts[rule, default: 0] += 1
                }
            }

            return ProcessConnectionGroup(
                id: key,
                processName: processName,
                processPath: processPath,
                connectionIDs: items.map(\.id),
                connectionCount: items.count,
                uploadTotal: upTotal,
                downloadTotal: downTotal,
                uploadRate: upRate,
                downloadRate: downRate,
                primaryOutboundSummary: summarizeTop(counts: outboundCounts, fallback: "—"),
                primaryRuleSummary: summarizeTop(counts: ruleCounts, fallback: "—"),
                isAllDirect: allDirect
            )
        }

        return groups.sorted { lhs, rhs in
            let ordered: Bool = switch sortBy {
            case .totalTraffic:
                lhs.totalTraffic != rhs.totalTraffic
                    ? (ascending ? lhs.totalTraffic < rhs.totalTraffic : lhs.totalTraffic > rhs.totalTraffic)
                    : lhs.processName.localizedStandardCompare(rhs.processName) == .orderedAscending
            case .download:
                lhs.downloadTotal != rhs.downloadTotal
                    ? (ascending ? lhs.downloadTotal < rhs.downloadTotal : lhs.downloadTotal > rhs.downloadTotal)
                    : lhs.processName.localizedStandardCompare(rhs.processName) == .orderedAscending
            case .connectionCount:
                lhs.connectionCount != rhs.connectionCount
                    ?
                    (ascending ? lhs.connectionCount < rhs.connectionCount : lhs.connectionCount > rhs
                        .connectionCount)
                    : lhs.processName.localizedStandardCompare(rhs.processName) == .orderedAscending
            case .processName:
                ascending
                    ? lhs.processName.localizedStandardCompare(rhs.processName) == .orderedAscending
                    : lhs.processName.localizedStandardCompare(rhs.processName) == .orderedDescending
            }
            return ordered
        }
    }

    private static func summarizeTop(counts: [String: Int], fallback: String) -> String {
        guard let top = counts.max(by: { lhs, rhs in
            if lhs.value != rhs.value { return lhs.value < rhs.value }
            return lhs.key > rhs.key
        }) else {
            return fallback
        }
        if counts.count <= 1 {
            return top.key
        }
        return "\(top.key) 等 \(counts.count) 项"
    }
}
