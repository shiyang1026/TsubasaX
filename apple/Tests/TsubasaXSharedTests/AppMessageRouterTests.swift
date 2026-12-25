import Foundation
import XCTest
@testable import TsubasaXCoreBridge
@testable import TsubasaXShared

private final class MockCoreServiceHandle: CoreServiceHandle, @unchecked Sendable {
    var mode = "Rule"
    var selectedGroup = ""
    var selectedOutbound = ""
    var closedConnectionID = ""
    var lastQueriedRoutePath = ""
    var pressureTriggered = false
    var networkResetTriggered = false

    func start() throws {}
    func close() throws {}
    func closeIdleConnections() {}
    func handleMemoryPressure(_: CoreMemoryPressureLevel) { pressureTriggered = true }
    func resetNetwork() throws { networkResetTriggered = true }

    func statusSnapshotJSON() throws -> Data {
        let json = """
        {"mode":"\(mode)","upload_total":10,"download_total":20,"active_connections":1,\
        "memory":{"process_footprint":20000000,"available_memory":30000000,\
        "heap_alloc":1000,"heap_inuse":2000,"num_goroutine":12}}
        """
        return Data(json.utf8)
    }

    func groupsSnapshotJSON() throws -> Data {
        Data("{\"groups\":[]}".utf8)
    }

    func connectionsSnapshotJSON(limit _: Int32) throws -> Data {
        let json = """
        {"upload_total":10,"download_total":20,"total_count":0,"truncated":false,"connections":[]}
        """
        return Data(json.utf8)
    }

    func queryControlRoute(path: String) throws -> Data {
        lastQueriedRoutePath = path
        if path.hasPrefix("/tsubasax/tsubasa/telemetry") {
            return Data("{\"outbounds\":[]}".utf8)
        }
        return Data("{}".utf8)
    }

    func setOutboundMode(_ newMode: String) throws {
        mode = newMode
    }

    func selectOutbound(group: String, outbound: String) throws {
        selectedGroup = group
        selectedOutbound = outbound
    }

    func closeConnection(id: String) throws {
        closedConnectionID = id
    }

    func closeAllConnections() throws {}

    func urlTestOutbound(tag _: String, url _: String, timeoutMS _: Int32) throws -> Int32 {
        42
    }

    func urlTestGroupJSON(group _: String, url _: String, timeoutMS _: Int32) throws -> Data {
        Data("{\"Tokyo\":42}".utf8)
    }
}

final class AppMessageRouterTests: XCTestCase {
    func testRoutesCoreActionsAndIncrementalLogs() throws {
        let mock = MockCoreServiceHandle()
        let ring = TsubasaXLogRingBuffer(capacity: 10)
        ring.append(level: "info", component: "ext", event: "boot", message: "first")
        ring.append(level: "warn", component: "ext", event: "mem", message: "second")

        let encoder = AtomicFileStore.makeDefaultEncoder()
        let decoder = AtomicFileStore.makeDefaultDecoder()

        var observedMode: OutboundMode?
        let setModeData = try encoder.encode(AppMessageRequest.setMode(.global))
        let setModeReply = AppMessageRouter.handle(
            requestData: setModeData,
            service: mock,
            logBuffer: ring
        ) { mode in
            observedMode = mode
        }
        let modeResp = try decoder.decode(AppMessageResponse.self, from: setModeReply)
        XCTAssertTrue(modeResp.ok)
        XCTAssertEqual(mock.mode, "Global")
        XCTAssertEqual(observedMode, .global)

        let logReq = try encoder.encode(AppMessageRequest.logs(sinceSeq: 1, limit: 10))
        let logReply = AppMessageRouter.handle(requestData: logReq, service: mock, logBuffer: ring)
        let logResp = try decoder.decode(AppMessageResponse.self, from: logReply)
        XCTAssertTrue(logResp.ok)
        XCTAssertEqual(logResp.logs?.count, 1)
        XCTAssertEqual(logResp.logs?.first?.message, "second")

        let urlReq = try encoder.encode(AppMessageRequest(action: .urlTestOutbound, outbound: "Tokyo"))
        let urlReply = AppMessageRouter.handle(requestData: urlReq, service: mock, logBuffer: ring)
        let urlResp = try decoder.decode(AppMessageResponse.self, from: urlReply)
        XCTAssertTrue(urlResp.ok)
        XCTAssertEqual(urlResp.delayMS, 42)

        let reclaimReq = try encoder.encode(AppMessageRequest(action: .reclaimMemory))
        _ = AppMessageRouter.handle(requestData: reclaimReq, service: mock, logBuffer: ring)
        XCTAssertTrue(mock.pressureTriggered)

        let noServiceReply = AppMessageRouter.handle(requestData: Data(), service: nil, logBuffer: ring)
        let noServiceResp = try decoder.decode(AppMessageResponse.self, from: noServiceReply)
        XCTAssertFalse(noServiceResp.ok)

        let telReq = try encoder.encode(AppMessageRequest(action: .telemetry, tag: "HK & TW +1=ok"))
        let telReply = AppMessageRouter.handle(requestData: telReq, service: mock, logBuffer: ring)
        let telResp = try decoder.decode(AppMessageResponse.self, from: telReply)
        XCTAssertTrue(telResp.ok)
        XCTAssertEqual(telResp.payloadJSON, "{\"outbounds\":[]}")
        XCTAssertEqual(mock.lastQueriedRoutePath, "/tsubasax/tsubasa/telemetry?tag=HK%20%26%20TW%20%2B1%3Dok")
    }

    func testStatusSnapshotDecodesPluginTelemetryTolerantly() throws {
        let json = """
        {"mode":"Rule","upload_total":10,"download_total":20,"active_connections":1,\
        "selected_default":"Tokyo","memory":{"process_footprint":100,"available_memory":200,\
        "heap_alloc":10,"heap_inuse":20,"num_goroutine":5},\
        "plugins":{"unknown_proto":{"arbitrary":true},"tsubasa":{"outbounds":[]}}}
        """
        let snap = try AtomicFileStore.makeDefaultDecoder().decode(CoreStatusSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snap.selectedDefault, "Tokyo")
        XCTAssertEqual(snap.tsubasa?.outbounds.count, 0)
        XCTAssertEqual(snap.memory.heapIdle, 0)
        XCTAssertEqual(snap.memory.heapReleased, 0)

        let fullMemoryJSON = """
        {"process_footprint":4096,"available_memory":8192,"heap_alloc":1024,\
        "heap_inuse":2048,"heap_idle":512,"heap_released":256,"num_goroutine":14}
        """
        let mem = try AtomicFileStore.makeDefaultDecoder().decode(
            MemoryStatsSnapshot.self,
            from: Data(fullMemoryJSON.utf8)
        )
        XCTAssertEqual(mem.heapIdle, 512)
        XCTAssertEqual(mem.heapReleased, 256)
        XCTAssertEqual(mem.numGoroutine, 14)
    }

    private struct StopSnapshotFixture {
        let uploadTotal: Int
        let downloadTotal: Int
        let bytesUp: Int
        let bytesDown: Int
        let lossRate: Double
        let pathJSON: String
    }

    private func makeStopSnapshotJSON(_ fixture: StopSnapshotFixture) -> String {
        """
        {
            "mode": "Rule",
            "upload_total": \(fixture.uploadTotal),
            "download_total": \(fixture.downloadTotal),
            "active_connections": 2,
            "selected_default": "Leaseweb-US",
            "memory": {
                "process_footprint": 22000000,
                "available_memory": 28000000,
                "heap_alloc": 4000000,
                "heap_inuse": 6000000,
                "num_goroutine": 28
            },
            "plugins": {
                "tsubasa": {
                    "outbounds": [{
                        "tag": "Leaseweb-US",
                        "channel_mode": "udp_streams_bbr",
                        "transport": "udp",
                        "active_transport": "udp",
                        "quiesced": false,
                        "active_connections": 2,
                        "open_streams": 2,
                        "streams_available": true,
                        "datagrams_available": true,
                        "rtt_ms": 148.4,
                        "min_rtt_ms": 141.2,
                        "btlbw_mbps": 124.56,
                        "loss_rate": \(fixture.lossRate),
                        "fec_enabled": false,
                        "harq_enabled": false,
                        "fec_delivered": 0,
                        "fec_recovered": 0,
                        "fec_repair_rate": 0,
                        "max_wire": 1452,
                        "bytes_up": \(fixture.bytesUp),
                        "bytes_down": \(fixture.bytesDown),
                        "secured": true,
                        "active_server": "203.0.113.10:443",
                        "quiesce_count": 0,
                        "fallback_count": 0,
                        "paths": [\(fixture.pathJSON)]
                    }]
                }
            }
        }
        """
    }

    func testTunnelStopLogContextFormatsTsubasaPathMetricsAndRatios() throws {
        let pathJSON = """
        {"id":0,"active":true,"dead":false,"rtt_ms":141.2,"loss_rate":0.032,\
        "known":true,"loss_in_rate":0.008,"in_known":true,"pressed":true,"sent":1500,"received":1488}
        """
        let json = makeStopSnapshotJSON(StopSnapshotFixture(
            uploadTotal: 1_000_000,
            downloadTotal: 2_000_000,
            bytesUp: 2_110_000,
            bytesDown: 2_180_000,
            lossRate: 0.032,
            pathJSON: pathJSON
        ))
        let snap = try AtomicFileStore.makeDefaultDecoder().decode(CoreStatusSnapshot.self, from: Data(json.utf8))
        let ctx = snap.tunnelStopLogContext(stopReason: 2)
        XCTAssertEqual(ctx["reason"], "2")
        XCTAssertEqual(ctx["inner_up"], "1000000")
        XCTAssertEqual(ctx["inner_down"], "2000000")
        XCTAssertEqual(ctx["channel_mode"], "udp_streams_bbr")
        XCTAssertEqual(ctx["wire_up"], "2110000")
        XCTAssertEqual(ctx["wire_down"], "2180000")
        XCTAssertEqual(ctx["up_ratio"], "2.11x")
        XCTAssertEqual(ctx["down_ratio"], "1.09x")
        XCTAssertEqual(ctx["min_rtt_ms"], "141.2")
        XCTAssertEqual(ctx["rtt_ms"], "148.4")
        XCTAssertEqual(ctx["btlbw_mbps"], "124.56")
        XCTAssertEqual(ctx["loss_pct"], "3.20%")
        XCTAssertEqual(ctx["max_wire"], "1452")
        XCTAssertEqual(ctx["path_sent"], "1500")
        XCTAssertEqual(ctx["path_recv"], "1488")
        XCTAssertEqual(ctx["path_pressed"], "true")
        XCTAssertEqual(ctx["path_loss_out_pct"], "3.20%")
        XCTAssertEqual(ctx["path_loss_in_pct"], "0.80%")
        XCTAssertNil(ctx["fec_delivered"])
    }

    func testTunnelStopLogContextPreservesZeroLossAndUnpressedAndHandlesEmptyTsubasa() throws {
        let zeroPathJSON = """
        {"id":0,"active":true,"dead":false,"rtt_ms":138.0,\
        "known":true,"in_known":true,"pressed":false,"sent":400,"received":400}
        """
        let json = makeStopSnapshotJSON(StopSnapshotFixture(
            uploadTotal: 500_000,
            downloadTotal: 500_000,
            bytesUp: 520_000,
            bytesDown: 510_000,
            lossRate: 0,
            pathJSON: zeroPathJSON
        ))
        let snap = try AtomicFileStore.makeDefaultDecoder().decode(CoreStatusSnapshot.self, from: Data(json.utf8))
        let ctx = snap.tunnelStopLogContext(stopReason: 1)
        XCTAssertEqual(ctx["path_loss_out_pct"], "0.00%")
        XCTAssertEqual(ctx["path_loss_in_pct"], "0.00%")
        XCTAssertEqual(ctx["path_pressed"], "false")

        let idleSnap = CoreStatusSnapshot(uploadTotal: 0, downloadTotal: 0)
        let idleCtx = idleSnap.tunnelStopLogContext(stopReason: 2)
        XCTAssertEqual(idleCtx, ["reason": "2", "inner_up": "0", "inner_down": "0"])
    }

    func testCoreRuntimeProviderDefaultReadProcessFootprintForwardsMemoryStats() {
        struct StubRuntime: CoreRuntimeProvider {
            let footprint: UInt64

            func version() -> String { "" }
            func coreVersion() -> String { "" }
            func singBoxVersion() -> String { "" }
            func deriveTsubasaPSK(password _: String) throws -> String { "" }
            func validateSRS(data _: Data) throws {}
            func ensureBaselineRulesets(directory _: String) throws -> String { "" }
            func checkConfig(_: String) throws {}
            func readMemoryStats() -> MemoryStatsSnapshot {
                MemoryStatsSnapshot(processFootprint: footprint)
            }

            func freeOSMemory() {}
        }

        let unavailable: any CoreRuntimeProvider = UnavailableCoreRuntime()
        XCTAssertEqual(unavailable.readProcessFootprint(), 0)

        let stub: any CoreRuntimeProvider = StubRuntime(footprint: 24_576_000)
        XCTAssertEqual(stub.readProcessFootprint(), 24_576_000)
    }
}
