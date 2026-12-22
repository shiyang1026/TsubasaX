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
}
