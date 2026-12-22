import Foundation
import XCTest
@testable import OroCoreBridge
@testable import OroShared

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
        if path.hasPrefix("/oro/tsubasa/telemetry") {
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
        let ring = OroLogRingBuffer(capacity: 10)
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
        XCTAssertEqual(mock.lastQueriedRoutePath, "/oro/tsubasa/telemetry?tag=HK%20%26%20TW%20%2B1%3Dok")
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
    }

    func testTunnelStopLogContextFormatsTsubasaPathMetricsAndRatios() throws {
        let json = """
        {
            "mode": "Rule",
            "upload_total": 1000000,
            "download_total": 2000000,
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
                        "loss_rate": 0.032,
                        "fec_enabled": false,
                        "harq_enabled": false,
                        "fec_delivered": 0,
                        "fec_recovered": 0,
                        "fec_repair_rate": 0,
                        "max_wire": 1452,
                        "bytes_up": 2110000,
                        "bytes_down": 2180000,
                        "secured": true,
                        "active_server": "23.80.91.63:443",
                        "quiesce_count": 0,
                        "fallback_count": 0,
                        "paths": [
                            {
                                "id": 0,
                                "active": true,
                                "dead": false,
                                "rtt_ms": 141.2,
                                "loss_rate": 0.032,
                                "known": true,
                                "loss_in_rate": 0.008,
                                "in_known": true,
                                "pressed": true,
                                "sent": 1500,
                                "received": 1488
                            }
                        ]
                    }]
                }
            }
        }
        """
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
        let zeroLossJSON = """
        {
            "mode": "Rule",
            "upload_total": 500000,
            "download_total": 500000,
            "active_connections": 0,
            "selected_default": "Leaseweb-US",
            "memory": {
                "process_footprint": 18000000,
                "available_memory": 32000000,
                "heap_alloc": 3000000,
                "heap_inuse": 5000000,
                "num_goroutine": 18
            },
            "plugins": {
                "tsubasa": {
                    "outbounds": [{
                        "tag": "Leaseweb-US",
                        "channel_mode": "udp_streams_bbr",
                        "transport": "udp",
                        "active_transport": "udp",
                        "quiesced": false,
                        "active_connections": 0,
                        "open_streams": 0,
                        "streams_available": true,
                        "datagrams_available": true,
                        "rtt_ms": 140.0,
                        "min_rtt_ms": 138.0,
                        "btlbw_mbps": 110.0,
                        "loss_rate": 0,
                        "fec_enabled": false,
                        "harq_enabled": false,
                        "fec_delivered": 0,
                        "fec_recovered": 0,
                        "fec_repair_rate": 0,
                        "max_wire": 1452,
                        "bytes_up": 520000,
                        "bytes_down": 510000,
                        "secured": true,
                        "active_server": "23.80.91.63:443",
                        "quiesce_count": 0,
                        "fallback_count": 0,
                        "paths": [
                            {
                                "id": 0,
                                "active": true,
                                "dead": false,
                                "rtt_ms": 138.0,
                                "known": true,
                                "in_known": true,
                                "pressed": false,
                                "sent": 400,
                                "received": 400
                            }
                        ]
                    }]
                }
            }
        }
        """
        let snap = try AtomicFileStore.makeDefaultDecoder().decode(
            CoreStatusSnapshot.self,
            from: Data(zeroLossJSON.utf8)
        )
        let ctx = snap.tunnelStopLogContext(stopReason: 1)
        XCTAssertEqual(ctx["path_loss_out_pct"], "0.00%")
        XCTAssertEqual(ctx["path_loss_in_pct"], "0.00%")
        XCTAssertEqual(ctx["path_pressed"], "false")

        let idleSnap = CoreStatusSnapshot(uploadTotal: 0, downloadTotal: 0)
        let idleCtx = idleSnap.tunnelStopLogContext(stopReason: 2)
        XCTAssertEqual(idleCtx, ["reason": "2", "inner_up": "0", "inner_down": "0"])
    }
}
