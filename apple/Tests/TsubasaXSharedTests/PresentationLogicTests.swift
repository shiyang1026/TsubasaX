import Foundation
import XCTest
@testable import TsubasaXShared

final class PresentationLogicTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsubasax-presentation-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testHomeBannerResolverCrashAndPermissionPriorities() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let trippedHistory = CrashHistoryRecord(
            abnormalExitTimestamps: [now.addingTimeInterval(-10)],
            circuitTrippedUntil: now.addingTimeInterval(85.2),
            lastSummary: "连续异常重启"
        )

        let highest = HomeBannerResolver.resolve(
            HomeBannerInput(
                crashHistory: trippedHistory,
                now: now,
                vpnPermissionDenied: true,
                lastErrorMessage: "连接失败",
                hasPendingConfigChanges: true,
                isTunnelActive: true,
                isIPCStale: true
            )
        )
        XCTAssertEqual(highest, .circuitBreakerTripped(remainingSeconds: 86, summary: "连续异常重启"))

        let expiredTripHistory = CrashHistoryRecord(
            abnormalExitTimestamps: [now.addingTimeInterval(-10)],
            circuitTrippedUntil: now.addingTimeInterval(-1),
            lastSummary: "上次异常中断"
        )
        XCTAssertNil(HomeBannerResolver.remainingCircuitCooldownSeconds(crashHistory: expiredTripHistory, now: now))
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(crashHistory: expiredTripHistory, now: now, vpnPermissionDenied: true)
            ),
            .crashDetected(summary: "上次异常中断")
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(vpnPermissionDenied: true, lastErrorMessage: "错误")
            ),
            .vpnPermissionDenied
        )
    }

    func testHomeBannerResolverRuntimePriorities() {
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(lastErrorMessage: "配置校验失败", hasPendingConfigChanges: true, isTunnelActive: true)
            ),
            .lastError(message: "配置校验失败")
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(hasPendingConfigChanges: true, isTunnelActive: true, isIPCStale: true)
            ),
            .pendingConfigChanges
        )
        XCTAssertNil(
            HomeBannerResolver.resolve(
                HomeBannerInput(hasPendingConfigChanges: true, isTunnelActive: false, isIPCStale: true)
            )
        )
        XCTAssertEqual(
            HomeBannerResolver.resolve(
                HomeBannerInput(isTunnelActive: true, isIPCStale: true)
            ),
            .ipcStale
        )
        XCTAssertNil(HomeBannerResolver.resolve(HomeBannerInput()))
    }

    func testLinkHealthEvaluatorHandlesSpeedtestSaturationIdleAndFECWindow() throws {
        func makeTelemetry(
            activeTransport: String = "udp",
            quiesced: Bool = false,
            lossRate: Double = 0,
            fecEnabled: Bool = false,
            fecDelivered: UInt64 = 0,
            fecRecovered: UInt64 = 0,
            fecRepairRate: Double = 0,
            pressed: Bool = false,
            activeConnections: Int = 8
        ) throws -> TsubasaOutboundTelemetry {
            let json = """
            {"tag":"JP-01","channel_mode":"udp_streams_bbr","transport":"udp",
            "active_transport":"\(activeTransport)","quiesced":\(quiesced),"active_connections":\(activeConnections),
            "open_streams":4,"streams_available":true,"datagrams_available":true,
            "rtt_ms":42,"min_rtt_ms":38,"btlbw_mbps":200,"loss_rate":\(lossRate),
            "fec_enabled":\(fecEnabled),"harq_enabled":false,"fec_delivered":\(fecDelivered),
            "fec_recovered":\(fecRecovered),"fec_repair_rate":\(fecRepairRate),"max_wire":1380,
            "bytes_up":1000,"bytes_down":2000,"secured":true,"active_server":"203.0.113.1:443",
            "quiesce_count":0,"fallback_count":0,
            "paths":[{"id":0,"active":true,"dead":false,"rtt_ms":38,"loss_rate":\(lossRate),
            "known":true,"pressed":\(pressed),"sent":1000,"received":900}]}
            """
            return try JSONDecoder().decode(TsubasaOutboundTelemetry.self, from: Data(json.utf8))
        }

        var evaluator = LinkHealthEvaluator()

        // 1. Speedtest bandwidth saturation (pressed == true) never trips degraded.
        let pressedSample = try makeTelemetry(lossRate: 0.20, pressed: true)
        XCTAssertEqual(evaluator.evaluate(pressedSample), .mildLoss(rate: 0.20))
        XCTAssertFalse(evaluator.evaluate(pressedSample).isDegraded)

        // 2. Post-Speedtest idle (no packet/byte progress) with iOS keepalive sockets (activeConnections > 0)
        // must never accumulate degraded samples from a frozen loss peak.
        let frozenPeak = try makeTelemetry(lossRate: 0.22, pressed: false, activeConnections: 12)
        for _ in 0..<5 {
            XCTAssertEqual(evaluator.evaluate(frozenPeak, hasTrafficProgress: false), .healthy)
        }

        // 3. Sustained unpressed high loss (>=15%) requires 3 consecutive samples with progress, recovers < 8%.
        let highSample = try makeTelemetry(lossRate: 0.18, pressed: false)
        let midSample = try makeTelemetry(lossRate: 0.10, pressed: false)
        let lowSample = try makeTelemetry(lossRate: 0.06, pressed: false)
        XCTAssertEqual(evaluator.evaluate(highSample), .mildLoss(rate: 0.18))
        XCTAssertEqual(evaluator.evaluate(highSample), .mildLoss(rate: 0.18))
        XCTAssertEqual(evaluator.evaluate(highSample), .degradedLoss(rate: 0.18))
        XCTAssertEqual(evaluator.evaluate(midSample), .degradedLoss(rate: 0.10))
        XCTAssertEqual(evaluator.evaluate(lowSample), .mildLoss(rate: 0.06))

        // 4. Quiesced or nil telemetry resets state cleanly.
        XCTAssertEqual(evaluator.evaluate(highSample), .mildLoss(rate: 0.18))
        let quiescedSample = try makeTelemetry(quiesced: true, lossRate: 0.30)
        XCTAssertEqual(evaluator.evaluate(quiescedSample), .healthy)
        XCTAssertEqual(evaluator.evaluate(nil), .healthy)

        // 5. Window-scoped FEC delta masks active datagram loss, while stale cumulative FEC does NOT mask stream loss.
        let fecBase = try makeTelemetry(
            lossRate: 0.18,
            fecEnabled: true,
            fecDelivered: 100,
            fecRecovered: 20,
            fecRepairRate: 0.20
        )
        _ = evaluator.evaluate(fecBase)
        let fecActiveRecovery = try makeTelemetry(
            lossRate: 0.18,
            fecEnabled: true,
            fecDelivered: 300,
            fecRecovered: 54,
            fecRepairRate: 0.18
        )
        XCTAssertEqual(evaluator.evaluate(fecActiveRecovery), .healthy)

        // Pure stream loss with no new FEC datagrams (deltaDelivered == 0) must still trip degraded.
        let streamLossWithStaleFEC = try makeTelemetry(
            lossRate: 0.25,
            fecEnabled: true,
            fecDelivered: 300,
            fecRecovered: 54,
            fecRepairRate: 0.18
        )
        XCTAssertEqual(evaluator.evaluate(streamLossWithStaleFEC), .mildLoss(rate: 0.25))
        XCTAssertEqual(evaluator.evaluate(streamLossWithStaleFEC), .mildLoss(rate: 0.25))
        XCTAssertEqual(evaluator.evaluate(streamLossWithStaleFEC), .degradedLoss(rate: 0.25))

        // 6. TCP fallback immediately reports tcpFallback.
        let tcpSample = try makeTelemetry(activeTransport: "tcp_tls", lossRate: 0)
        XCTAssertEqual(evaluator.evaluate(tcpSample), .tcpFallback)
    }

    func testNodeQueryPlannerFiltersAndSortsDeterministically() {
        let subA = UUID()
        let subB = UUID()
        let nodes = [
            TsubasaNode(name: "Tokyo-02", server: "203.0.113.2:443", subscriptionID: subA, enabled: true),
            TsubasaNode(name: "HongKong-01", server: "203.0.113.1:443", subscriptionID: subA, enabled: true),
            TsubasaNode(name: "US-Disabled", server: "203.0.113.3:443", subscriptionID: subB, enabled: false),
            TsubasaNode(name: "Singapore-Timeout", server: "203.0.113.4:443", subscriptionID: subB, enabled: true),
        ]
        let delays = [
            "Tokyo-02": 48,
            "Singapore-Timeout": 0,
        ]
        let subNames = [subA: "亚洲专线", subB: "美洲集群"]

        let byLatency = NodeQueryPlanner.filterAndSort(
            nodes: nodes,
            searchText: "",
            filter: .enabledOnly,
            sort: .latencyAscending,
            delays: delays,
            subscriptionNames: subNames
        )
        XCTAssertEqual(byLatency.map(\.name), ["Tokyo-02", "HongKong-01", "Singapore-Timeout"])

        let bySubSearch = NodeQueryPlanner.filterAndSort(
            nodes: nodes,
            searchText: "美洲",
            filter: .all,
            sort: .nameAscending,
            delays: delays,
            subscriptionNames: subNames
        )
        XCTAssertEqual(bySubSearch.map(\.name), ["Singapore-Timeout", "US-Disabled"])
    }

    func testOutboundDisplayNameAndDecimalFormatter() {
        XCTAssertEqual(OutboundDisplayName.logicalTag(for: "Edge::tsubasa"), "Edge")
        XCTAssertEqual(OutboundDisplayName.logicalTag(for: "Edge::anytls"), "Edge")
        XCTAssertEqual(OutboundDisplayName.logicalTag(for: "Edge"), "Edge")
        XCTAssertEqual(OutboundDisplayName.displayName(for: "Edge::tsubasa"), "Edge")
        XCTAssertEqual(OutboundDisplayName.displayName(for: "Edge::anytls"), "Edge")
        XCTAssertEqual(OutboundDisplayName.displayName(for: TsubasaXConstants.outboundDirect), "直连")
        XCTAssertEqual(OutboundDisplayName.displayName(for: TsubasaXConstants.outboundBlock), "拦截")
        XCTAssertEqual(OutboundDisplayName.displayName(for: "日本 01"), "日本 01")
        XCTAssertEqual(OutboundDisplayName.ruleActionTitle(reject: true, outbound: "默认出口"), "拦截")
        XCTAssertEqual(OutboundDisplayName.ruleActionTitle(reject: false, outbound: "direct"), "直连")
        XCTAssertEqual(OutboundDisplayName.groupTypeTitle(for: "urltest"), "自动测速")
        XCTAssertEqual(OutboundDisplayName.rulesetOriginTitle(for: "remote"), "在线更新")

        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(0), "0 B")
        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(1023), "1023 B")
        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(1024), "1.0 KB")
        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(1536 * 1024), "1.5 MB")
        XCTAssertEqual(ByteRateFormatter.formatDecimalBytes(186 * 1024 * 1024), "186 MB")
        XCTAssertEqual(ByteRateFormatter.formatDecimalRate(2560 * 1024), "2.5 MB/s")
        XCTAssertEqual(ByteRateFormatter.formatDecimalRate(65 * 1024), "65 KB/s")
        XCTAssertEqual(ByteRateFormatter.formatRate(1536 * 1024), "1.5 MB/s")
        XCTAssertEqual(ByteRateFormatter.formatBytes(16 * 1024 * 1024), "16.0 MiB")
    }

    func testLatencyTierAndDefaultsAlignment() {
        XCTAssertEqual(LatencyTier.classify(nil), .timeout)
        XCTAssertEqual(LatencyTier.classify(0), .timeout)
        XCTAssertEqual(LatencyTier.classify(-5), .timeout)
        XCTAssertEqual(LatencyTier.classify(1), .good)
        XCTAssertEqual(LatencyTier.classify(249), .good)
        XCTAssertEqual(LatencyTier.classify(250), .fair)
        XCTAssertEqual(LatencyTier.classify(499), .fair)
        XCTAssertEqual(LatencyTier.classify(500), .poor)

        XCTAssertEqual(TsubasaXConstants.defaultURLTest, "http://www.gstatic.com/generate_204")
        XCTAssertEqual(TsubasaXConstants.defaultFakeIPTTL, 60)
        XCTAssertTrue(DesktopNetworkSettings.defaultMacOSTUNExcludeIPv6.contains("fd00::/8"))
        XCTAssertFalse(DesktopNetworkSettings.defaultMacOSTUNExcludeIPv6.contains("fc00::/7"))

        let bypass = DesktopNetworkSettings.defaultBypassDomains
        XCTAssertFalse(bypass.contains("<local>"))
        for required in ["::1", "*.localhost", "*.home.arpa", "*.lan", "captive.apple.com", "timestamp.apple.com"] {
            XCTAssertTrue(bypass.contains(required), "missing bypass entry: \(required)")
        }
    }

    func testRulesetStoreRemoveBackupsKeepsActiveFiles() throws {
        let dir = try makeTempDir()
        let store = RulesetStore(directory: dir, maxBudgetBytes: 256)
        _ = try store.stageAndReplace(
            tag: "geosite-cn",
            url: "https://example.com/a.srs",
            data: Data("v1".utf8),
            etag: "e1"
        ) { _ in }
        _ = try store.stageAndReplace(
            tag: "geosite-cn",
            url: "https://example.com/a.srs",
            data: Data("v2".utf8),
            etag: "e2"
        ) { _ in }

        XCTAssertTrue(store.hasBackup(for: "geosite-cn"))
        store.removeBackups()
        XCTAssertFalse(store.hasBackup(for: "geosite-cn"))
        XCTAssertEqual(try Data(contentsOf: store.fileURL(for: "geosite-cn")), Data("v2".utf8))
    }
}
