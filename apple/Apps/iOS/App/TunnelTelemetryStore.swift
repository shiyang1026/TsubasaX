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
    var isIPCStale = false

    private var lastUploadBytes: Int64?
    private var lastDownloadBytes: Int64?
    private var lastSampleTime: Date?
    private(set) var lastLogSeq: UInt64 = 0
    private var consecutivePollFailures = 0

    var isTCPFallbackActive: Bool {
        guard let primary = coreStatus.primaryTsubasaTelemetry else { return false }
        return primary.activeTransport == "tcp" || primary.activeTransport == "tcp_tls"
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
        recordTrafficSample(uploadTotal: snapshot.uploadTotal, downloadTotal: snapshot.downloadTotal)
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
        lastLogSeq = 0
        consecutivePollFailures = 0
        isIPCStale = false
        resolvedDefaultNode = ""
        testingNodeTags = []
        logs = []
    }

    func resetAll() {
        resetForDisconnect()
        coreStatus = CoreStatusSnapshot()
        groups = []
        connections = ConnectionsSnapshotEnvelope()
        logs = []
        trafficSamples = []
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
