import Darwin
import Foundation
import TsubasaXDesktopCore
import XCTest

final class TsubasaXIPCClientRetryTests: XCTestCase {
    func testIPCDisconnectRetryAndLifecycleErrorClassification() async throws {
        XCTAssertTrue(IPCRequest.ping.isSafeToRetryOnDisconnect)
        XCTAssertTrue(IPCRequest.getStatus.isSafeToRetryOnDisconnect)
        XCTAssertTrue(IPCRequest.stopCore(gracefulTimeoutMS: 5000).isSafeToRetryOnDisconnect)
        XCTAssertFalse(IPCRequest.reloadConfig(configPath: "/tmp/c.json").isSafeToRetryOnDisconnect)

        let alreadyStopped = TsubasaXIPCClientError.protocolFailure(
            IPCProtocolError(code: .invalidState, message: "core is already stopped", retryable: false)
        )
        XCTAssertTrue(alreadyStopped.isCoreAlreadyStopped)
        XCTAssertFalse(alreadyStopped.isCoreAlreadyRunning)

        let alreadyRunning = TsubasaXIPCClientError.protocolFailure(
            IPCProtocolError(code: .invalidState, message: "core is already running or transitioning", retryable: false)
        )
        XCTAssertTrue(alreadyRunning.isCoreAlreadyRunning)
        XCTAssertFalse(alreadyRunning.isCoreAlreadyStopped)

        // Verify stale closed Unix socket reconnects and succeeds on stopCore.
        let socketPath = "/tmp/tsubasax-ipc-retry-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(socketPath) }

        let serverFD = try TestUnixSocketServer.bind(path: socketPath)
        defer { Darwin.close(serverFD) }

        let serverTask = Task.detached {
            // Connection 1: complete handshake, then drop immediately to simulate stale idle socket.
            let fd1 = Darwin.accept(serverFD, nil, nil)
            if fd1 >= 0 {
                if let reqData = TestUnixSocketServer.readFrame(fd: fd1),
                   let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
                   let reqID = obj["id"] as? UInt64
                {
                    let reply = TestUnixSocketServer.replyJSON(method: "handshake", reqID: reqID)
                    if let frame = try? TsubasaXIPCFramer.encodeFrame(Data(reply.utf8)) {
                        TestUnixSocketServer.writeAll(fd: fd1, data: frame)
                    }
                }
                Darwin.close(fd1)
            }
            // Connection 2: accept reconnect, handle handshake + stop_core.
            let fd2 = Darwin.accept(serverFD, nil, nil)
            guard fd2 >= 0 else { return }
            defer { Darwin.close(fd2) }
            for _ in 0..<2 {
                guard let reqData = TestUnixSocketServer.readFrame(fd: fd2),
                      let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
                      let reqID = obj["id"] as? UInt64,
                      let payload = obj["payload"] as? [String: Any],
                      let method = payload["method"] as? String
                else { break }
                let reply = TestUnixSocketServer.replyJSON(method: method, reqID: reqID)
                if let frame = try? TsubasaXIPCFramer.encodeFrame(Data(reply.utf8)) {
                    TestUnixSocketServer.writeAll(fd: fd2, data: frame)
                }
            }
        }

        let client = TsubasaXIPCClient(socketPath: socketPath, ioTimeoutSeconds: 5)
        _ = try await client.connectAndHandshake()
        try await Task.sleep(for: .milliseconds(50))
        let stopAck = try await client.stopCore()
        XCTAssertEqual(stopAck.state, .stopped)

        await client.disconnect()
        await serverTask.value
    }
}
