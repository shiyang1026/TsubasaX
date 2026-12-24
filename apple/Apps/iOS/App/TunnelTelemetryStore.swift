import Foundation
import Observation
import OroShared

// Isolates high-frequency 1.5s polling telemetry from configuration and navigation state
// so views reading static config never invalidate when traffic samples tick.
@MainActor
@Observable
final class TunnelTelemetryStore {
    var coreStatus = CoreStatusSnapshot()
    var resolvedDefaultNode = ""
    var groups: [GroupSnapshotInfo] = []
    var connections = ConnectionsSnapshotEnvelope()
    var logs: [OroLogEntry] = []
    var trafficSamples: [TrafficSample] = []
    var nodeDelays: [String: Int] = [:]
    var testingNodeTags: Set<String> = []
    var linkHealth: LinkHealthStatus = .healthy
    var isIPCStale = false

    private var lastUploadBytes: Int64?
    private var lastDownloadBytes: Int64?
    private var lastSampleTime: Date?
    private var lastPrimaryTag: String?
    private var lastQuiesceCount: UInt64?
    private var lastTsubasaBytes: UInt64?
    private var lastPathPackets: UInt64?
    private var healthEvaluator = LinkHealthEvaluator()
    private(set) var lastLogSeq: UInt64 = 0
    private var consecutivePollFailures = 0

    var isTCPFallbackActive: Bool {
        linkHealth == .tcpFallback
    }

    var latestTrafficSample: TrafficSample? {
        trafficSamples.last
    }

    func seedFromSharedSnapshot(_ snapshot: TunnelSharedStatusSnapshot) {
        guard snapshot.processFootprintBytes > 0 else { return }
        coreStatus = CoreStatusSnapshot(
            mode: snapshot.outboundMode.clashModeName,
            selectedDefault: snapshot.selectedDefault.isEmpty ? nil : snapshot.selectedDefault,
            memory: MemoryStatsSnapshot(processFootprint: snapshot.processFootprintBytes)
        )
        if !snapshot.selectedDefault.isEmpty {
            resolvedDefaultNode = snapshot.selectedDefault
        }
    }

    func applyStatusSnapshot(_ snapshot: CoreStatusSnapshot) {
        consecutivePollFailures = 0
        if isIPCStale {
            isIPCStale = false
        }
        if coreStatus != snapshot {
            coreStatus = snapshot
        }
        if let selected = snapshot.selectedDefault, !selected.isEmpty, resolvedDefaultNode != selected {
            resolvedDefaultNode = selected
        }
        let isDirectSnapshot = snapshot.mode.caseInsensitiveCompare("Direct") == .orderedSame
            || snapshot.selectedDefault == OroConstants.outboundDirect
        if isDirectSnapshot {
            resetLinkHealthTracking()
        } else {
            evaluateLinkHealth(for: snapshot.primaryTsubasaTelemetry)
        }
        recordTrafficSample(uploadTotal: snapshot.uploadTotal, downloadTotal: snapshot.downloadTotal)
    }

    private func evaluateLinkHealth(for primary: TsubasaOutboundTelemetry?) {
        guard let primary, !primary.quiesced else {
            resetLinkHealthTracking()
            return
        }
        let totalBytes = primary.bytesUp &+ primary.bytesDown
        let pathPackets = primary.primaryActivePath.map { $0.sent &+ $0.received }
        let sessionChanged = primary.tag != lastPrimaryTag
            || primary.quiesceCount != lastQuiesceCount
            || (lastTsubasaBytes.map { totalBytes < $0 } ?? false)
            || (lastPathPackets.flatMap { prev in pathPackets.map { $0 < prev } } ?? false)
        if sessionChanged {
            healthEvaluator.reset()
            lastPrimaryTag = primary.tag
            lastQuiesceCount = primary.quiesceCount
            lastTsubasaBytes = totalBytes
            lastPathPackets = pathPackets
            let nextHealth = healthEvaluator.evaluate(primary, hasTrafficProgress: true)
            if linkHealth != nextHealth {
                linkHealth = nextHealth
            }
            return
        }

        let bytesAdvanced = lastTsubasaBytes.map { totalBytes > $0 } ?? true
        let packetsAdvanced = lastPathPackets.flatMap { prev in pathPackets.map { $0 > prev } } ?? false
        lastTsubasaBytes = totalBytes
        lastPathPackets = pathPackets
        let nextHealth = healthEvaluator.evaluate(primary, hasTrafficProgress: bytesAdvanced || packetsAdvanced)
        if linkHealth != nextHealth {
            linkHealth = nextHealth
        }
    }

    private func resetLinkHealthTracking() {
        lastPrimaryTag = nil
        lastQuiesceCount = nil
        lastTsubasaBytes = nil
        lastPathPackets = nil
        healthEvaluator.reset()
        if linkHealth != .healthy {
            linkHealth = .healthy
        }
    }

    @discardableResult
    func recordPollFailure() -> Bool {
        consecutivePollFailures += 1
        if consecutivePollFailures >= 3, !isIPCStale {
            isIPCStale = true
            return true
        }
        return false
    }

    func applyGroups(_ incomingGroups: [GroupSnapshotInfo]) -> String? {
        if groups != incomingGroups {
            groups = incomingGroups
        }
        for grp in incomingGroups {
            if let delays = grp.delays {
                for (tag, ms) in delays where nodeDelays[tag] != Int(ms) {
                    nodeDelays[tag] = Int(ms)
                }
            }
        }
        let defNow = incomingGroups.first(where: { $0.tag == OroConstants.groupDefault })?.now
        return (defNow?.isEmpty == false) ? defNow : nil
    }

    func applyConnections(_ parsed: ConnectionsSnapshotEnvelope) {
        if connections != parsed {
            connections = parsed
        }
    }

    func appendLiveLogs(_ incoming: [OroLogEntry]) {
        guard !incoming.isEmpty else { return }
        if let newest = incoming.last?.seq {
            lastLogSeq = max(lastLogSeq, newest)
        }
        logs.append(contentsOf: incoming)
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
    }

    func replaceWithHistoricalLogs(_ entries: [OroLogEntry]) {
        logs = entries
    }

    func clearVisibleLogs() {
        logs = []
    }

    func resetForDisconnect() {
        lastUploadBytes = nil
        lastDownloadBytes = nil
        lastSampleTime = nil
        resetLinkHealthTracking()
        lastLogSeq = 0
        consecutivePollFailures = 0
        isIPCStale = false
        coreStatus = CoreStatusSnapshot()
        resolvedDefaultNode = ""
        groups = []
        connections = ConnectionsSnapshotEnvelope()
        trafficSamples = []
        testingNodeTags = []
        logs = []
    }

    func resetAll() {
        resetForDisconnect()
        nodeDelays = [:]
    }

    private func recordTrafficSample(uploadTotal: Int64, downloadTotal: Int64) {
        let now = Date()
        if let prevUp = lastUploadBytes, let prevDn = lastDownloadBytes, let prevTime = lastSampleTime {
            let dt = max(0.2, now.timeIntervalSince(prevTime))
            let upRate = Double(max(0, uploadTotal - prevUp)) / dt
            let dnRate = Double(max(0, downloadTotal - prevDn)) / dt
            trafficSamples.append(
                TrafficSample(timestamp: now, uploadBytesPerSec: upRate, downloadBytesPerSec: dnRate)
            )
            if trafficSamples.count > 60 {
                trafficSamples.removeFirst(trafficSamples.count - 60)
            }
        }
        lastUploadBytes = uploadTotal
        lastDownloadBytes = downloadTotal
        lastSampleTime = now
    }
}
