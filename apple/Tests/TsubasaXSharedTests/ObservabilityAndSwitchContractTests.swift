import Foundation
import XCTest
@testable import TsubasaXDesktopCore
@testable import TsubasaXShared

final class ObservabilityAndSwitchContractTests: XCTestCase {
    func testProcessConnectionAggregationAndUnknownFallback() {
        let records = [
            ConnectionGroupRecord(
                id: "c1",
                processName: "Safari",
                processPath: "/Applications/Safari.app/Contents/MacOS/Safari",
                target: "example.com:443",
                outbound: "Tokyo",
                rule: "GEOSITE (google)",
                upload: 100,
                download: 500,
                uploadRate: 10,
                downloadRate: 50,
                isDirect: false
            ),
            ConnectionGroupRecord(
                id: "c2",
                processName: "safari",
                processPath: "",
                target: "cdn.example.com:443",
                outbound: "Direct",
                rule: "GEOIP (cn)",
                upload: 50,
                download: 200,
                uploadRate: 5,
                downloadRate: 20,
                isDirect: true
            ),
            ConnectionGroupRecord(
                id: "c3",
                processName: "—",
                processPath: "",
                target: "1.1.1.1:53",
                outbound: "Direct",
                rule: "MATCH",
                upload: 10,
                download: 20,
                isDirect: true
            ),
            ConnectionGroupRecord(
                id: "c4",
                processName: "",
                processPath: "/usr/bin/curl",
                target: "api.example.com:443",
                outbound: "Tokyo",
                rule: "DOMAIN",
                upload: 300,
                download: 900,
                isDirect: false
            ),
        ]

        let groups = ConnectionGrouping.aggregate(records: records, sortBy: .totalTraffic, ascending: false)
        XCTAssertEqual(groups.map(\.processName), ["curl", "Safari", "系统/其他"])

        let safari = groups[1]
        XCTAssertEqual(safari.connectionCount, 2)
        XCTAssertEqual(safari.uploadTotal, 150)
        XCTAssertEqual(safari.downloadTotal, 700)
        XCTAssertEqual(safari.uploadRate, 15)
        XCTAssertEqual(safari.downloadRate, 70)
        XCTAssertEqual(safari.processPath, "/Applications/Safari.app/Contents/MacOS/Safari")
        XCTAssertTrue(safari.primaryOutboundSummary.contains("等 2 项"))
        XCTAssertFalse(safari.isAllDirect)

        let unknown = groups[2]
        XCTAssertEqual(unknown.processName, ConnectionGrouping.unknownProcessName)
        XCTAssertTrue(unknown.isAllDirect)
    }

    func testConnectionRateTrackerAndFreezeSnapshot() {
        var tracker = ConnectionRateTracker()
        let first = tracker.update(
            samples: [ConnectionTrafficCounter(id: "a", upload: 100, download: 200)],
            at: 10.0
        )
        XCTAssertEqual(first["a"], ConnectionRateSample(uploadRate: 0, downloadRate: 0))

        let second = tracker.update(
            samples: [ConnectionTrafficCounter(id: "a", upload: 600, download: 1200)],
            at: 12.0
        )
        XCTAssertEqual(second["a"], ConnectionRateSample(uploadRate: 250, downloadRate: 500))

        // Counter reset must not underflow.
        let resetSample = tracker.update(
            samples: [ConnectionTrafficCounter(id: "a", upload: 10, download: 20)],
            at: 13.0
        )
        XCTAssertEqual(resetSample["a"], ConnectionRateSample(uploadRate: 0, downloadRate: 0))

        var freeze = ConnectionFreezeSnapshot<ConnectionGroupRecord>()
        let initial = [
            ConnectionGroupRecord(id: "c1", processName: "A", download: 100),
            ConnectionGroupRecord(id: "c2", processName: "B", download: 50),
        ]
        freeze.setFrozen(true, currentItems: initial)

        // Live order flipped (c2 > c1) and c3 inserted, but frozen view preserves [c1, c2] while refreshing numbers.
        let updated = [
            ConnectionGroupRecord(id: "c3", processName: "C", download: 999),
            ConnectionGroupRecord(id: "c2", processName: "B", download: 500),
            ConnectionGroupRecord(id: "c1", processName: "A", download: 120),
        ]
        let whileFrozen = freeze.resolve(liveItems: updated)
        XCTAssertEqual(whileFrozen.map(\.id), ["c1", "c2"])
        XCTAssertEqual(whileFrozen.first?.download, 120)
        XCTAssertEqual(whileFrozen.last?.download, 500)

        freeze.setFrozen(false, currentItems: updated)
        let afterResume = freeze.resolve(liveItems: updated)
        XCTAssertEqual(afterResume.map(\.id), ["c3", "c2", "c1"])

        // Duplicate IDs in snapshot or live updates must deduplicate cleanly without fatalError.
        let duplicated = [
            ConnectionGroupRecord(id: "dup", processName: "A", download: 10),
            ConnectionGroupRecord(id: "dup", processName: "A", download: 25),
            ConnectionGroupRecord(id: "ok", processName: "B", download: 5),
        ]
        freeze.setFrozen(true, currentItems: duplicated)
        let resolvedDup = freeze.resolve(liveItems: duplicated)
        XCTAssertEqual(resolvedDup.map(\.id), ["dup", "ok"])
        XCTAssertEqual(resolvedDup.first?.download, 25)

        // String-slice process path normalization handles both POSIX and Windows separators.
        XCTAssertEqual(ConnectionGrouping.normalizeProcessName("", processPath: "/usr/bin/curl/"), "curl")
        XCTAssertEqual(ConnectionGrouping.normalizeProcessName("", processPath: "C:\\Apps\\app.exe"), "app.exe")
    }

    func testTelemetryScorecardDecodingAndLegacyCompatibility() throws {
        let withScorecard = """
        {
          "tag": "Tokyo", "channel_mode": "udp", "transport": "udp", "active_transport": "udp",
          "quiesced": false, "active_connections": 2, "open_streams": 4, "streams_available": true,
          "datagrams_available": true, "rtt_ms": 42.5, "min_rtt_ms": 38.0, "btlbw_mbps": 120.0,
          "loss_rate": 0.002, "fec_enabled": true, "harq_enabled": false, "fec_delivered": 100,
          "fec_recovered": 2, "fec_repair_rate": 0.02, "max_wire": 1350, "bytes_up": 1024,
          "bytes_down": 2048, "secured": true, "active_server": "198.51.100.1:443",
          "quiesce_count": 0, "fallback_count": 0,
          "score_points": 88, "score_available": true,
          "scorecard": "rtt=42ms loss=0.2% score=88",
          "scorecard_updated_at": "2026-12-27T14:00:00Z"
        }
        """
        let decoded = try JSONDecoder().decode(TsubasaOutboundTelemetry.self, from: Data(withScorecard.utf8))
        XCTAssertTrue(decoded.scoreAvailable)
        XCTAssertEqual(decoded.scorePoints, 88)
        XCTAssertEqual(decoded.scorecard, "rtt=42ms loss=0.2% score=88")
        let details = TsubasaLinkDetails(telemetry: decoded)
        XCTAssertTrue(details.hasScorecardInfo)
        XCTAssertEqual(TsubasaTelemetryFormatter.score(details.scorePoints), "88/100")
        XCTAssertFalse(TsubasaTelemetryFormatter.scorecardUpdatedTime(details.scorecardUpdatedAt).isEmpty)

        // Legacy payload omitting scorecard fields must decode cleanly.
        let legacy = """
        {
          "tag": "Legacy", "channel_mode": "udp", "transport": "udp", "active_transport": "udp",
          "quiesced": false, "active_connections": 0, "open_streams": 0, "streams_available": true,
          "datagrams_available": true, "rtt_ms": 0, "min_rtt_ms": 0, "btlbw_mbps": 0,
          "loss_rate": 0, "fec_enabled": false, "harq_enabled": false, "fec_delivered": 0,
          "fec_recovered": 0, "fec_repair_rate": 0, "max_wire": 0, "bytes_up": 0,
          "bytes_down": 0, "secured": false, "active_server": "", "quiesce_count": 0, "fallback_count": 0
        }
        """
        let legacyDecoded = try JSONDecoder().decode(TsubasaOutboundTelemetry.self, from: Data(legacy.utf8))
        XCTAssertFalse(legacyDecoded.scoreAvailable)
        XCTAssertEqual(legacyDecoded.scorePoints, 0)
        XCTAssertFalse(TsubasaLinkDetails(telemetry: legacyDecoded).hasScorecardInfo)
    }

    func testSelectorSwitchDTOAndMetricsEndpoint() throws {
        let req = SelectorSwitchRequest(group: "默认出站", target: "Tokyo", prewarm: true, force: false, timeoutMS: 4000)
        let data = try JSONEncoder().encode(req)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(root["group"] as? String, "默认出站")
        XCTAssertEqual(root["target"] as? String, "Tokyo")
        XCTAssertEqual(root["prewarm"] as? Bool, true)
        XCTAssertEqual(root["force"] as? Bool, false)
        XCTAssertEqual(root["timeout_ms"] as? Int, 4000)

        let failJSON = """
        {"switched":false,"previous":"Osaka","target":"Tokyo","reason":"handshake timeout","prewarmed":false}
        """
        let resp = try JSONDecoder().decode(SelectorSwitchResponse.self, from: Data(failJSON.utf8))
        XCTAssertFalse(resp.switched)
        XCTAssertEqual(resp.previous, "Osaka")
        XCTAssertEqual(resp.target, "Tokyo")
        XCTAssertEqual(resp.reason, "handshake timeout")

        let client = try ControlAPIClient(
            credentials: ControlAPICredentials(addr: "127.0.0.1:19090", bearerToken: "secret-tok")
        )
        XCTAssertEqual(client.metricsEndpointURLString, "http://127.0.0.1:19090/metrics")
        XCTAssertFalse(client.metricsEndpointURLString.contains("secret-tok"))
    }
}
