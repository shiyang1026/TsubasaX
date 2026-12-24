import Foundation

public struct TrafficHistorySnapshot: Codable, Sendable, Equatable {
    public let intervalSeconds: Int
    public let endUnix: Int64
    public let up: [Int64]
    public let down: [Int64]

    enum CodingKeys: String, CodingKey {
        case intervalSeconds = "interval_seconds"
        case endUnix = "end_unix"
        case up
        case down
    }

    public init(
        intervalSeconds: Int = 1,
        endUnix: Int64 = 0,
        up: [Int64] = [],
        down: [Int64] = []
    ) {
        self.intervalSeconds = intervalSeconds
        self.endUnix = endUnix
        self.up = up
        self.down = down
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        intervalSeconds = try container.decodeIfPresent(Int.self, forKey: .intervalSeconds) ?? 1
        endUnix = try container.decodeIfPresent(Int64.self, forKey: .endUnix) ?? 0
        up = try container.decodeIfPresent([Int64].self, forKey: .up) ?? []
        down = try container.decodeIfPresent([Int64].self, forKey: .down) ?? []
    }
}

public struct TrafficSample: Sendable, Equatable, Identifiable {
    public let timestamp: Date
    public let uploadBytesPerSec: Double
    public let downloadBytesPerSec: Double

    public var id: Date {
        timestamp
    }

    public init(
        timestamp: Date = Date(),
        uploadBytesPerSec: Double,
        downloadBytesPerSec: Double
    ) {
        self.timestamp = timestamp
        self.uploadBytesPerSec = max(0, uploadBytesPerSec)
        self.downloadBytesPerSec = max(0, downloadBytesPerSec)
    }

    public static func from(history: TrafficHistorySnapshot) -> [TrafficSample] {
        let count = min(history.up.count, history.down.count)
        guard count > 0 else { return [] }
        let stepSeconds = Int64(max(1, history.intervalSeconds))
        let divisor = Double(stepSeconds)
        let firstUnix = history.endUnix - Int64(count - 1) * stepSeconds
        var samples: [TrafficSample] = []
        samples.reserveCapacity(count)
        for idx in 0..<count {
            let bucketUnix = firstUnix + Int64(idx) * stepSeconds
            samples.append(
                TrafficSample(
                    timestamp: Date(timeIntervalSince1970: Double(bucketUnix)),
                    uploadBytesPerSec: Double(max(0, history.up[idx])) / divisor,
                    downloadBytesPerSec: Double(max(0, history.down[idx])) / divisor
                )
            )
        }
        return samples
    }
}
