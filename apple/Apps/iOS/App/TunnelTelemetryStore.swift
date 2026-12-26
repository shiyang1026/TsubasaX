import Foundation
import Observation
import TsubasaXShared

// Isolates high-frequency polling telemetry from configuration and navigation state
// and separates slowly-changing display fields so top/control bars skip redraws on traffic ticks.
@MainActor
@Observable
final class TunnelTelemetryStore {
    var coreStatus = CoreStatusSnapshot()
    var resolvedDefaultNode = ""
    var groups: [GroupSnapshotInfo] = []
    var connections = ConnectionsSnapshotEnvelope()
    var dnsDecisions = DNSDecisionsSnapshot()
    var logs: [TsubasaXLogEntry] = []
    var trafficSamples: [TrafficSample] = []
    var nodeDelays: [String: Int] = [:]
    var testingNodeTags: Set<String> = []
    var linkHealth: LinkHealthStatus = .healthy
    var isTCPFallbackActive = false
    var hasElevatedLoss = false
    var displayedRTTMS: Int?
    var channelIndicator: TsubasaXChannelIndicator?
    var lastSessionSummary: LastSessionSummary?
    var isIPCStale = false

    private var peakActiveConnections = 0
    private var hasReceivedStatusInSession = false
    private var hasCapturedCurrentSession = false
    private var lastTrafficHistory: TrafficHistorySnapshot?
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
            resolvedDefaultNode = OutboundDisplayName.logicalTag(for: snapshot.selectedDefault)
        }
    }

    func applyStatusSnapshot(_ snapshot: CoreStatusSnapshot) {
        consecutivePollFailures = 0
        hasReceivedStatusInSession = true
        if isIPCStale {
            isIPCStale = false
        }
        let storedStatus = snapshot.withoutTrafficHistory()
        if coreStatus != storedStatus {
            coreStatus = storedStatus
        }
        if snapshot.activeConnections > peakActiveConnections {
            peakActiveConnections = snapshot.activeConnections
        }
        if let selected = snapshot.selectedDefault, !selected.isEmpty {
            let normalized = OutboundDisplayName.logicalTag(for: selected)
            if resolvedDefaultNode != normalized {
                resolvedDefaultNode = normalized
            }
        }
        let isDirectSnapshot = snapshot.mode.caseInsensitiveCompare("Direct") == .orderedSame
            || snapshot.selectedDefault == TsubasaXConstants.outboundDirect
        if isDirectSnapshot {
            resetLinkHealthTracking()
            updateDisplayedHeaderMetrics(for: nil)
        } else {
            let primary = snapshot.primaryTsubasaTelemetry
            evaluateLinkHealth(for: primary)
            updateDisplayedHeaderMetrics(for: primary)
        }
        if let history = snapshot.trafficHistory {
            applyTrafficHistory(history)
        } else {
            recordTrafficSample(uploadTotal: snapshot.uploadTotal, downloadTotal: snapshot.downloadTotal)
        }
    }

    func pauseDeltaSampling() {
        lastUploadBytes = nil
        lastDownloadBytes = nil
        lastSampleTime = nil
    }

    func captureSessionSummaryIfNeeded(startedAt: Date?, endedAt: Date = Date()) {
        guard !hasCapturedCurrentSession else { return }
        let down = UInt64(max(0, coreStatus.downloadTotal))
        let up = UInt64(max(0, coreStatus.uploadTotal))
        let peak = max(peakActiveConnections, coreStatus.activeConnections)
        let hasTrafficOrConn = down > 0 || up > 0 || peak > 0
        // Preserve any prior valid summary if the tunnel disconnected before the first status poll returned.
        guard hasTrafficOrConn || (hasReceivedStatusInSession && startedAt != nil) else { return }
        hasCapturedCurrentSession = true
        lastSessionSummary = LastSessionSummary(
            startedAt: startedAt ?? endedAt,
            endedAt: endedAt,
            downloadBytes: down,
            uploadBytes: up,
            peakConnections: peak
        )
    }

    private func updateDisplayedHeaderMetrics(for primary: TsubasaOutboundTelemetry?) {
        let nextRTT: Int? = if let rtt = primary?.rttMS, rtt > 0 {
            Int(rtt.rounded())
        } else {
            nil
        }
        if displayedRTTMS != nextRTT {
            displayedRTTMS = nextRTT
        }
        let nextChannel = TsubasaXChannelIndicator(telemetry: primary)
        if channelIndicator != nextChannel {
            channelIndicator = nextChannel
        }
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
            applyLinkHealth(healthEvaluator.evaluate(primary, hasTrafficProgress: true))
            return
        }

        let bytesAdvanced = lastTsubasaBytes.map { totalBytes > $0 } ?? true
        let packetsAdvanced = lastPathPackets.flatMap { prev in pathPackets.map { $0 > prev } } ?? false
        lastTsubasaBytes = totalBytes
        lastPathPackets = pathPackets
        applyLinkHealth(healthEvaluator.evaluate(primary, hasTrafficProgress: bytesAdvanced || packetsAdvanced))
    }

    private func applyLinkHealth(_ nextHealth: LinkHealthStatus) {
        if linkHealth != nextHealth {
            linkHealth = nextHealth
        }
        let nextFallback = nextHealth == .tcpFallback
        if isTCPFallbackActive != nextFallback {
            isTCPFallbackActive = nextFallback
        }
        let nextElevated = nextHealth.hasElevatedLoss
        if hasElevatedLoss != nextElevated {
            hasElevatedLoss = nextElevated
        }
    }

    private func resetLinkHealthTracking() {
        lastPrimaryTag = nil
        lastQuiesceCount = nil
        lastTsubasaBytes = nil
        lastPathPackets = nil
        healthEvaluator.reset()
        applyLinkHealth(.healthy)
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
                for (tag, ms) in delays {
                    let logicalTag = OutboundDisplayName.logicalTag(for: tag)
                    if nodeDelays[logicalTag] != Int(ms) {
                        nodeDelays[logicalTag] = Int(ms)
                    }
                }
            }
        }
        let defNow = incomingGroups.first(where: { $0.tag == TsubasaXConstants.groupDefault })
            .map { OutboundDisplayName.logicalTag(for: $0.now) }
        return (defNow?.isEmpty == false) ? defNow : nil
    }

    func applyConnections(_ parsed: ConnectionsSnapshotEnvelope) {
        if connections != parsed {
            connections = parsed
        }
    }

    func applyDNSDecisions(_ parsed: DNSDecisionsSnapshot) {
        if dnsDecisions != parsed {
            dnsDecisions = parsed
        }
    }

    func appendLiveLogs(_ incoming: [TsubasaXLogEntry]) {
        guard !incoming.isEmpty else { return }
        if let newest = incoming.last?.seq {
            lastLogSeq = max(lastLogSeq, newest)
        }
        logs.append(contentsOf: incoming)
        if logs.count > 500 {
            logs.removeFirst(logs.count - 500)
        }
    }

    func replaceWithHistoricalLogs(_ entries: [TsubasaXLogEntry]) {
        logs = entries
    }

    func clearVisibleLogs() {
        logs = []
    }

    func resetForDisconnect() {
        peakActiveConnections = 0
        hasReceivedStatusInSession = false
        hasCapturedCurrentSession = false
        lastTrafficHistory = nil
        lastUploadBytes = nil
        lastDownloadBytes = nil
        lastSampleTime = nil
        resetLinkHealthTracking()
        displayedRTTMS = nil
        channelIndicator = nil
        lastLogSeq = 0
        consecutivePollFailures = 0
        isIPCStale = false
        coreStatus = CoreStatusSnapshot()
        resolvedDefaultNode = ""
        groups = []
        connections = ConnectionsSnapshotEnvelope()
        dnsDecisions = DNSDecisionsSnapshot()
        trafficSamples = []
        testingNodeTags = []
        logs = []
    }

    func resetAll() {
        resetForDisconnect()
        lastSessionSummary = nil
        nodeDelays = [:]
    }
}

extension TunnelTelemetryStore {
    private func applyTrafficHistory(_ history: TrafficHistorySnapshot) {
        guard lastTrafficHistory != history else {
            return
        }
        lastTrafficHistory = history
        let nextSamples = TrafficSample.from(history: history)
        if !nextSamples.isEmpty || !trafficSamples.isEmpty {
            trafficSamples = nextSamples
        }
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
