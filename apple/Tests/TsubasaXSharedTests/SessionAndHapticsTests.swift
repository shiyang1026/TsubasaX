import Foundation
import XCTest
@testable import TsubasaXShared

final class SessionAndHapticsTests: XCTestCase {
    func testLastSessionSummaryFormatting() {
        let end = Date(timeIntervalSince1970: 1_700_010_000)

        let shortSession = LastSessionSummary(
            startedAt: end.addingTimeInterval(-35),
            endedAt: end,
            downloadBytes: 512_000,
            uploadBytes: 128_000,
            peakConnections: 4
        )
        XCTAssertEqual(shortSession.formattedDuration, "35s")
        XCTAssertEqual(shortSession.totalBytes, 640_000)
        XCTAssertEqual(shortSession.formattedEndedAgo(relativeTo: end.addingTimeInterval(20)), "刚刚结束")

        let exactHour = LastSessionSummary(
            startedAt: end.addingTimeInterval(-3600),
            endedAt: end,
            downloadBytes: 1000,
            uploadBytes: 0,
            peakConnections: -2
        )
        XCTAssertEqual(exactHour.formattedDuration, "1h")
        XCTAssertEqual(exactHour.peakConnections, 0)

        let longSession = LastSessionSummary(
            startedAt: end.addingTimeInterval(-5400),
            endedAt: end,
            downloadBytes: 1_000_000_000,
            uploadBytes: 200_000_000,
            peakConnections: 34
        )
        XCTAssertEqual(longSession.formattedDuration, "1h 30m")
        XCTAssertEqual(longSession.formattedEndedAgo(relativeTo: end.addingTimeInterval(15 * 60)), "15 分钟前")
        XCTAssertEqual(longSession.formattedEndedAgo(relativeTo: end.addingTimeInterval(3 * 3600)), "3 小时前")
        XCTAssertEqual(longSession.formattedEndedAgo(relativeTo: end.addingTimeInterval(30 * 3600)), "此前会话")
    }

    func testTunnelOutcomeTrackerCausalityAndNoSpuriousHaptics() {
        var tracker = TunnelOutcomeTracker()

        // Cold launch / foreground restore without user action never triggers outcome haptics.
        XCTAssertNil(tracker.resolve(lifecycleState: .connected))
        XCTAssertNil(tracker.resolve(lifecycleState: .degraded))
        XCTAssertNil(tracker.resolve(lifecycleState: .disconnected))

        // User-initiated connect -> connected fires .connected exactly once.
        tracker.markUserConnectRequested()
        XCTAssertNil(tracker.resolve(lifecycleState: .connecting))
        XCTAssertEqual(tracker.resolve(lifecycleState: .connected), .connected)
        XCTAssertNil(tracker.resolve(lifecycleState: .connected))
        XCTAssertNil(tracker.resolve(lifecycleState: .degraded))

        // User-initiated connect failure fires .failed exactly once.
        tracker.markUserConnectRequested()
        XCTAssertEqual(tracker.resolve(lifecycleState: .disconnected, didFail: true), .failed)
        XCTAssertNil(tracker.resolve(lifecycleState: .disconnected, didFail: true))

        // Tunnel dropping mid-connect also reports .failed.
        tracker.markUserConnectRequested()
        XCTAssertEqual(tracker.resolve(lifecycleState: .disconnected), .failed)

        // User-initiated disconnect fires .disconnected once.
        tracker.markUserDisconnectRequested()
        XCTAssertNil(tracker.resolve(lifecycleState: .disconnecting))
        XCTAssertEqual(tracker.resolve(lifecycleState: .disconnected), .disconnected)
        XCTAssertNil(tracker.resolve(lifecycleState: .disconnected))

        // Silent internal reconnect clears disconnect outcome before user connect.
        tracker.markUserDisconnectRequested()
        tracker.clearPending()
        XCTAssertNil(tracker.resolve(lifecycleState: .disconnected))
        tracker.markUserConnectRequested()
        XCTAssertEqual(tracker.resolve(lifecycleState: .connected), .connected)
    }

    func testTelemetryPollingCadenceScalesForTabAndLowPowerMode() {
        XCTAssertEqual(
            TelemetryPollingCadence.intervalMilliseconds(isLiveTelemetryVisible: true, isLowPowerMode: false),
            1500
        )
        XCTAssertEqual(
            TelemetryPollingCadence.intervalMilliseconds(isLiveTelemetryVisible: true, isLowPowerMode: true),
            3000
        )
        XCTAssertEqual(
            TelemetryPollingCadence.intervalMilliseconds(isLiveTelemetryVisible: false, isLowPowerMode: false),
            6000
        )
        XCTAssertEqual(
            TelemetryPollingCadence.intervalMilliseconds(isLiveTelemetryVisible: false, isLowPowerMode: true),
            10000
        )
    }

    func testChannelIndicatorClassification() throws {
        func makeTelemetry(
            quiesced: Bool = false,
            activeTransport: String = "udp",
            channelMode: String = "udp_streams_bbr"
        ) throws -> TsubasaOutboundTelemetry {
            let json = """
            {"tag":"JP-01","channel_mode":"\(channelMode)","transport":"udp",
            "active_transport":"\(activeTransport)","quiesced":\(quiesced),"active_connections":1,
            "open_streams":1,"streams_available":true,"datagrams_available":true,
            "rtt_ms":40,"min_rtt_ms":35,"btlbw_mbps":100,"loss_rate":0,
            "fec_enabled":false,"harq_enabled":false,"fec_delivered":0,
            "fec_recovered":0,"fec_repair_rate":0,"max_wire":1380,
            "bytes_up":100,"bytes_down":200,"secured":true,"active_server":"203.0.113.1:443",
            "quiesce_count":0,"fallback_count":0}
            """
            return try JSONDecoder().decode(TsubasaOutboundTelemetry.self, from: Data(json.utf8))
        }

        XCTAssertNil(TsubasaXChannelIndicator(telemetry: nil))
        XCTAssertEqual(try TsubasaXChannelIndicator(telemetry: makeTelemetry(quiesced: true)), .quiesced)
        XCTAssertEqual(try TsubasaXChannelIndicator(telemetry: makeTelemetry(activeTransport: "faketcp")), .faketcp)
        XCTAssertEqual(try TsubasaXChannelIndicator(telemetry: makeTelemetry(channelMode: "udp_streams_bbr")), .udp)
        XCTAssertEqual(try TsubasaXChannelIndicator(telemetry: makeTelemetry(channelMode: "tcp_tls")), .tcpFallback)
        XCTAssertEqual(try TsubasaXChannelIndicator(telemetry: makeTelemetry(channelMode: "idle")), .idle)
    }

    func testTrafficHistorySnapshotDecodingAndConversion() throws {
        let json = """
        {"mode":"Rule","upload_total":1000,"download_total":5000,"active_connections":3,
        "traffic_history":{"interval_seconds":1,"end_unix":1700000010,"up":[100,0,-5],"down":[500,200,900]}}
        """
        let snapshot = try JSONDecoder().decode(CoreStatusSnapshot.self, from: Data(json.utf8))
        let history = try XCTUnwrap(snapshot.trafficHistory)
        XCTAssertEqual(history.intervalSeconds, 1)
        XCTAssertEqual(history.endUnix, 1_700_000_010)

        let samples = TrafficSample.from(history: history)
        XCTAssertEqual(samples, TrafficSample.from(history: history))
        XCTAssertEqual(samples.count, 3)
        XCTAssertEqual(samples[0].timestamp, Date(timeIntervalSince1970: 1_700_000_008))
        XCTAssertEqual(samples[0].uploadBytesPerSec, 100)
        XCTAssertEqual(samples[0].downloadBytesPerSec, 500)
        XCTAssertEqual(samples[2].timestamp, Date(timeIntervalSince1970: 1_700_000_010))
        XCTAssertEqual(samples[2].uploadBytesPerSec, 0)
        XCTAssertEqual(samples[2].downloadBytesPerSec, 900)
        XCTAssertNil(snapshot.withoutTrafficHistory().trafficHistory)
        XCTAssertEqual(snapshot.withoutTrafficHistory().downloadTotal, 5000)

        let emptySamples = TrafficSample.from(history: TrafficHistorySnapshot(intervalSeconds: 1, endUnix: 100))
        XCTAssertTrue(emptySamples.isEmpty)

        let legacyJSON = """
        {"mode":"Rule","upload_total":10,"download_total":20,"active_connections":1}
        """
        let legacy = try JSONDecoder().decode(CoreStatusSnapshot.self, from: Data(legacyJSON.utf8))
        XCTAssertNil(legacy.trafficHistory)
    }
}
