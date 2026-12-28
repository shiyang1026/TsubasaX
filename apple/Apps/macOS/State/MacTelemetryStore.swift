import Foundation
import Observation
import TsubasaXDesktopCore
import TsubasaXShared

// Isolated 1Hz telemetry store so oscilloscope ticks and menu bar speeds never trigger
// SwiftUI body recomputation in Rules, Policies, Connections, Logs, or Settings views.
@Observable
@MainActor
final class MacTelemetryStore {
    private static let maxSamples = 60

    var samples: [TrafficSample] = []
    var downloadRate: Double = 0
    var uploadRate: Double = 0
    var downloadTotal: UInt64 = 0
    var uploadTotal: UInt64 = 0
    var activeConnectionsCount = 0
    var peakConnections = 0
    var tsubasaTelemetry: TsubasaOutboundTelemetry?
    var linkHealth: LinkHealthStatus = .healthy

    private var linkHealthEvaluator = LinkHealthEvaluator()
    private var lastTrafficProgressBytes: UInt64 = 0

    func hydrate(from history: TrafficHistorySnapshot) {
        let hydrated = Array(TrafficSample.from(history: history).suffix(Self.maxSamples))
        guard !hydrated.isEmpty else { return }
        samples = hydrated
        if let latest = hydrated.last {
            downloadRate = latest.downloadBytesPerSec
            uploadRate = latest.uploadBytesPerSec
        }
    }

    func appendTrafficTick(_ tick: LiveTrafficTick, now: Date = Date()) {
        let down = Double(tick.down)
        let up = Double(tick.up)
        downloadRate = down
        uploadRate = up
        downloadTotal &+= tick.down
        uploadTotal &+= tick.up

        samples.append(
            TrafficSample(
                timestamp: now,
                uploadBytesPerSec: up,
                downloadBytesPerSec: down
            )
        )
        if samples.count > Self.maxSamples {
            samples.removeFirst(samples.count - Self.maxSamples)
        }
    }

    func updateConnectionTotals(download: UInt64, upload: UInt64, activeCount: Int) {
        downloadTotal = max(downloadTotal, download)
        uploadTotal = max(uploadTotal, upload)
        activeConnectionsCount = activeCount
        peakConnections = max(peakConnections, activeCount)
    }

    func updateTsubasaTelemetry(_ telemetry: TsubasaOutboundTelemetry?) {
        if tsubasaTelemetry != telemetry {
            tsubasaTelemetry = telemetry
        }
        let currentBytes = (telemetry?.bytesDown ?? 0) &+ (telemetry?.bytesUp ?? 0)
        let hasProgress = currentBytes > lastTrafficProgressBytes
        lastTrafficProgressBytes = currentBytes
        let nextHealth = linkHealthEvaluator.evaluate(telemetry, hasTrafficProgress: hasProgress)
        if linkHealth != nextHealth {
            linkHealth = nextHealth
        }
    }

    func resetForDisconnect(startedAt: Date?) -> LastSessionSummary? {
        let summary: LastSessionSummary? = if let startedAt, downloadTotal > 0 || uploadTotal > 0 {
            LastSessionSummary(
                startedAt: startedAt,
                endedAt: Date(),
                downloadBytes: downloadTotal,
                uploadBytes: uploadTotal,
                peakConnections: peakConnections
            )
        } else {
            nil
        }
        samples = []
        downloadRate = 0
        uploadRate = 0
        downloadTotal = 0
        uploadTotal = 0
        activeConnectionsCount = 0
        peakConnections = 0
        tsubasaTelemetry = nil
        linkHealthEvaluator.reset()
        lastTrafficProgressBytes = 0
        linkHealth = .healthy
        return summary
    }
}
