import Darwin
import Foundation
import XCTest
@testable import TsubasaXDesktopCore
@testable import TsubasaXShared

final class TsubasaXDesktopCoreTests: XCTestCase {
    func testAppSettingsDecodesLegacyIOSJSONWithDesktopDefaults() throws {
        let legacyJSON = """
        {
          "theme": "dark",
          "language": "zh-cn",
          "outboundMode": "global",
          "rulesetCadence": "daily",
          "urlTestURL": "https://example.com/204",
          "logLevel": "warn",
          "dns": {
            "disableFakeIP": false,
            "fakeIPv4Range": "198.18.0.0/15",
            "fakeIPv6Range": "fc00::/18",
            "remoteProtocol": "doh",
            "remoteServer": "1.1.1.1",
            "directProtocol": "doh",
            "directServer": "223.5.5.5",
            "bootstrapServer": "",
            "enableIPv6": false
          },
          "mobileNetwork": {
            "tunStack": "system",
            "conservativeMTU": false,
            "includeAllNetworks": false,
            "excludeLocalNetworks": true,
            "excludeAPNs": true,
            "excludeCellularServices": true,
            "onDemandEnabled": false,
            "tunIPv4Address": "172.19.0.1/30",
            "tunIPv6Address": "fdfe:dcba:9876::1/126"
          },
          "onboardingCompleted": true
        }
        """

        let decoded = try JSONDecoder().decode(AppSettings.self, from: Data(legacyJSON.utf8))
        XCTAssertEqual(decoded.theme, .dark)
        XCTAssertEqual(decoded.outboundMode, .global)
        XCTAssertEqual(decoded.desktopNetwork.inboundMode, .systemProxy)
        XCTAssertEqual(decoded.desktopNetwork.mixedPort, 7890)
        XCTAssertFalse(decoded.desktopNetwork.allowLAN)
        XCTAssertTrue(decoded.desktopNetwork.excludeLocalAndContinuityInTUN)
        XCTAssertTrue(decoded.desktopPreferences.hideDockOnWindowClose)
        XCTAssertFalse(decoded.desktopPreferences.showMenuBarSpeed)
        XCTAssertFalse(decoded.desktopPreferences.confirmQuitWhenActive)
    }

    func testDesktopProfileGeneratorInjectsPasswordAllowLANProcessRulesAndTUNExcludes() throws {
        let node = TsubasaNode(name: "Tokyo-01", server: "jp.example.com:443")
        var settings = AppSettings()
        settings.desktopNetwork.mixedPort = 17890
        settings.desktopNetwork.allowLAN = true
        settings.desktopNetwork.excludeLocalAndContinuityInTUN = true
        settings.dns.enableIPv6 = true

        let config = AppConfig(
            nodes: [node],
            userRules: [
                UserRule(kind: .processName, pattern: "Cursor", outbound: TsubasaXConstants.groupAI),
            ],
            settings: settings
        )

        let rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(
                isIOS: false,
                nodeSecrets: [node.id: NodeSecretCredentials(password: "secret-pass", viaPassword: "relay-pass")]
            )
        )

        let obj = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(rendered.json.utf8)) as? [String: Any]
        )
        XCTAssertNil(obj["services"])

        let inbounds = try XCTUnwrap(obj["inbounds"] as? [[String: Any]])
        XCTAssertEqual(inbounds.count, 2)
        XCTAssertEqual(inbounds[0]["type"] as? String, "mixed")
        XCTAssertEqual(inbounds[0]["listen"] as? String, "0.0.0.0")
        XCTAssertEqual(inbounds[0]["listen_port"] as? Int, 17890)
        XCTAssertEqual(inbounds[0]["set_system_proxy"] as? Bool, false)

        let excludes = try XCTUnwrap(inbounds[1]["route_exclude_address"] as? [String])
        XCTAssertTrue(excludes.contains("100.64.0.0/10"))
        XCTAssertTrue(excludes.contains("169.254.0.0/16"))
        XCTAssertTrue(excludes.contains("fe80::/10"))

        let outbounds = try XCTUnwrap(obj["outbounds"] as? [[String: Any]])
        let tsubasa = try XCTUnwrap(outbounds.first(where: { ($0["tag"] as? String) == "Tokyo-01" }))
        XCTAssertEqual(tsubasa["password"] as? String, "secret-pass")
        XCTAssertEqual(tsubasa["via_password"] as? String, "relay-pass")
        XCTAssertNil(tsubasa["psk"])

        let route = try XCTUnwrap(obj["route"] as? [String: Any])
        XCTAssertEqual(route["find_process"] as? Bool, true)
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        XCTAssertTrue(rules.contains { ($0["process_name"] as? [String]) == ["Cursor"] })

        let ruleSets = try XCTUnwrap(route["rule_set"] as? [[String: Any]])
        let ruleSetPaths = ruleSets.compactMap { $0["path"] as? String }
        XCTAssertEqual(ruleSetPaths, ["rulesets/geosite-cn.srs", "rulesets/geoip-cn.srs", "rulesets/geosite-ai.srs"])
        XCTAssertFalse(rendered.json.contains("\\/"))
    }

    func testConnectionMetadataSanitizesSingBoxProcessUserSuffix() {
        let meta = DesktopConnectionMetadata(
            network: "tcp",
            connType: "mixed",
            sourceIP: "127.0.0.1",
            destinationIP: "1.1.1.1",
            sourcePort: "55123",
            destinationPort: "443",
            host: "example.com",
            processPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome (sia)"
        )
        XCTAssertEqual(
            meta.sanitizedProcessPath,
            "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"
        )
        let conn = DesktopActiveConnection(
            id: "1",
            metadata: meta,
            upload: 100,
            download: 200,
            start: "",
            chains: ["Tokyo-01"],
            rule: "RuleSet",
            rulePayload: "geosite-ai"
        )
        XCTAssertEqual(conn.displayProcess, "Google Chrome")

        let noSuffix = DesktopConnectionMetadata(
            network: "tcp",
            connType: "tun",
            sourceIP: "172.19.0.1",
            destinationIP: "8.8.8.8",
            sourcePort: "55124",
            destinationPort: "443",
            host: "",
            processPath: "/usr/bin/curl"
        )
        XCTAssertEqual(noSuffix.sanitizedProcessPath, "/usr/bin/curl")
    }

    func testIPCErrorAdminClassificationAndIdempotentRetryPolicy() {
        let unauthorized = TsubasaXIPCClientError.protocolFailure(
            IPCProtocolError(code: .unauthorized, message: "authorization required", retryable: false)
        )
        XCTAssertTrue(unauthorized.isAdminPrivilegeRequired)

        let genericFailure = TsubasaXIPCClientError.protocolFailure(
            IPCProtocolError(code: .internal, message: "requires administrator privileges", retryable: false)
        )
        XCTAssertFalse(genericFailure.isAdminPrivilegeRequired)

        XCTAssertTrue(IPCRequest.ping.isIdempotentRead)
        XCTAssertTrue(IPCRequest.getStatus.isIdempotentRead)
        XCTAssertTrue(IPCRequest.getControlAPICredentials.isIdempotentRead)
        XCTAssertFalse(IPCRequest.stopCore(gracefulTimeoutMS: 3000).isIdempotentRead)
        XCTAssertFalse(IPCRequest.setInboundMode(mode: .off).isIdempotentRead)
    }
}

final class TsubasaXDesktopIPCAndLifecycleTests: XCTestCase {
    func testIPCWireProtocolMatchesRustSerdeSchema() throws {
        let startReq = IPCRequestEnvelope(
            id: 7,
            payload: .startCore(
                configPath: "/tmp/base.json",
                workingDir: nil,
                tempDir: nil,
                inboundMode: .systemProxy(listenAddr: "127.0.0.1:7890", bypassList: ["localhost"]),
                outboundMode: .rule
            )
        )
        let encoded = try JSONEncoder().encode(startReq)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(json["version"] as? Int, 1)
        XCTAssertEqual(json["id"] as? Int, 7)

        let payload = try XCTUnwrap(json["payload"] as? [String: Any])
        XCTAssertEqual(payload["method"] as? String, "start_core")
        let params = try XCTUnwrap(payload["params"] as? [String: Any])
        let inbound = try XCTUnwrap(params["inbound_mode"] as? [String: Any])
        XCTAssertEqual(inbound["type"] as? String, "system_proxy")
        XCTAssertEqual(inbound["listen_addr"] as? String, "127.0.0.1:7890")
        XCTAssertEqual(params["outbound_mode"] as? String, "rule")

        let unitReq = IPCRequestEnvelope(id: 8, payload: .getStatus)
        let unitJSON = try XCTUnwrap(
            try JSONSerialization.jsonObject(with: JSONEncoder().encode(unitReq)) as? [String: Any]
        )
        let unitPayload = try XCTUnwrap(unitJSON["payload"] as? [String: Any])
        XCTAssertEqual(unitPayload["method"] as? String, "get_status")
        XCTAssertNil(unitPayload["params"])

        let responseJSON = """
        {
          "version": 1,
          "id": 8,
          "result": {
            "status": "ok",
            "data": {
              "type": "status",
              "value": {
                "helper_version": "0.1.0",
                "helper_pid": 4242,
                "uptime_secs": 99,
                "core_state": "running",
                "core_pid": 5151,
                "active_config_path": "/tmp/active.json",
                "inbound_mode": {
                  "type": "tun",
                  "interface_name": "utun7",
                  "mtu": 1500,
                  "strict_route": true,
                  "ipv6": false
                },
                "outbound_mode": "rule",
                "network_snapshot_present": true,
                "last_error": null,
                "resolved_mixed_addr": "127.0.0.1:7890",
                "control_api_addr": "127.0.0.1:9090",
                "last_recovery_summary": null
              }
            }
          }
        }
        """
        let decoded = try JSONDecoder().decode(IPCResponseEnvelope.self, from: Data(responseJSON.utf8))
        guard case let .ok(.status(status)) = decoded.result else {
            XCTFail("Expected ok status response")
            return
        }
        XCTAssertEqual(status.coreState, .running)
        XCTAssertEqual(status.resolvedMixedAddr, "127.0.0.1:7890")
        XCTAssertEqual(status.inboundMode, .tun(interfaceName: "utun7", mtu: 1500, strictRoute: true, ipv6: false))
    }

    func testIPCFramerValidatesLengthBoundsAndRoundTrip() throws {
        let payload = Data("{\"ok\":true}".utf8)
        let frame = try TsubasaXIPCFramer.encodeFrame(payload)
        XCTAssertEqual(frame.count, 4 + payload.count)
        let decodedLen = try TsubasaXIPCFramer.decodeLengthHeader(Data(frame.prefix(4)))
        XCTAssertEqual(decodedLen, payload.count)

        XCTAssertThrowsError(try TsubasaXIPCFramer.encodeFrame(Data())) { err in
            XCTAssertEqual(err as? TsubasaXIPCFramerError, .emptyFrame)
        }
        XCTAssertThrowsError(try TsubasaXIPCFramer.decodeLengthHeader(Data([0, 0, 0, 0]))) { err in
            XCTAssertEqual(err as? TsubasaXIPCFramerError, .emptyFrame)
        }
        XCTAssertThrowsError(try TsubasaXIPCFramer.decodeLengthHeader(Data([0x10, 0, 0, 0]))) { err in
            XCTAssertEqual(err as? TsubasaXIPCFramerError, .frameTooLarge(0x1000_0000))
        }
    }

    func testIPCClientRealUnixSocketHandshakeAndPingRoundTrip() async throws {
        let socketPath = "/tmp/tsubasax-ipc-test-\(UUID().uuidString.prefix(8)).sock"
        defer { unlink(socketPath) }

        let serverFD = try TestUnixSocketServer.bind(path: socketPath)
        defer { Darwin.close(serverFD) }

        let serverTask = Task.detached {
            let clientFD = Darwin.accept(serverFD, nil, nil)
            guard clientFD >= 0 else { return }
            defer { Darwin.close(clientFD) }

            for _ in 0..<2 {
                guard let reqData = TestUnixSocketServer.readFrame(fd: clientFD),
                      let obj = try? JSONSerialization.jsonObject(with: reqData) as? [String: Any],
                      let reqID = obj["id"] as? UInt64,
                      let payload = obj["payload"] as? [String: Any],
                      let method = payload["method"] as? String
                else { break }

                let reply = TestUnixSocketServer.replyJSON(method: method, reqID: reqID)
                if let frame = try? TsubasaXIPCFramer.encodeFrame(Data(reply.utf8)) {
                    TestUnixSocketServer.writeAll(fd: clientFD, data: frame)
                }
            }
        }

        let client = TsubasaXIPCClient(socketPath: socketPath, ioTimeoutSeconds: 5)
        let ack = try await client.connectAndHandshake()
        XCTAssertEqual(ack.helperVersion, "0.1.0")
        XCTAssertEqual(ack.platform, "macos")

        let serverTime = try await client.ping()
        XCTAssertEqual(serverTime, 1_735_000_000)

        await client.disconnect()
        await serverTask.value
    }

    func testMacPollingCoordinatorGuaranteesZeroIdleWork() {
        let hiddenIdle = MacPollingCoordinator.plan(
            for: MacPollingVisibility(
                isCoreRunning: true,
                isMainWindowVisible: false,
                activeTab: .overview,
                isMenuBarPopoverOpen: false,
                showMenuBarSpeed: false,
                isLowPowerMode: false,
                isSystemAsleep: false
            )
        )
        XCTAssertEqual(hiddenIdle, .idle)
        XCTAssertFalse(hiddenIdle.hasAnyLiveWork)

        let asleep = MacPollingCoordinator.plan(
            for: MacPollingVisibility(
                isCoreRunning: true,
                isMainWindowVisible: true,
                activeTab: .overview,
                isMenuBarPopoverOpen: true,
                showMenuBarSpeed: true,
                isLowPowerMode: false,
                isSystemAsleep: true
            )
        )
        XCTAssertEqual(asleep, .idle)

        let popoverOnly = MacPollingCoordinator.plan(
            for: MacPollingVisibility(
                isCoreRunning: true,
                isMainWindowVisible: false,
                activeTab: .overview,
                isMenuBarPopoverOpen: true,
                showMenuBarSpeed: false,
                isLowPowerMode: false,
                isSystemAsleep: false
            )
        )
        XCTAssertTrue(popoverOnly.connectTrafficStream)
        XCTAssertFalse(popoverOnly.connectLogStream)
        XCTAssertNil(popoverOnly.connectionsPollIntervalMS)

        let logsLowPower = MacPollingCoordinator.plan(
            for: MacPollingVisibility(
                isCoreRunning: true,
                isMainWindowVisible: true,
                activeTab: .logs,
                isMenuBarPopoverOpen: false,
                showMenuBarSpeed: false,
                isLowPowerMode: true,
                isSystemAsleep: false
            )
        )
        XCTAssertFalse(logsLowPower.connectTrafficStream)
        XCTAssertTrue(logsLowPower.connectLogStream)
        XCTAssertNil(logsLowPower.connectionsPollIntervalMS)
    }

    func testShellProxyExporterAndPathValidator() {
        XCTAssertEqual(
            ShellProxyExporter.exportCommand(mixedAddr: "127.0.0.1:7890", format: .zshBash),
            "export https_proxy=http://127.0.0.1:7890 http_proxy=http://127.0.0.1:7890 all_proxy=socks5://127.0.0.1:7890"
        )
        XCTAssertEqual(
            ShellProxyExporter.exportCommand(mixedAddr: "127.0.0.1:17890", format: .fish),
            "set -gx https_proxy http://127.0.0.1:17890; set -gx http_proxy http://127.0.0.1:17890; set -gx all_proxy socks5://127.0.0.1:17890"
        )

        XCTAssertTrue(
            MacAppPathValidator.shouldPromptMoveToApplications(
                bundlePath: "/Volumes/TsubasaX/TsubasaX.app",
                homeDirectory: "/Users/test"
            )
        )
        XCTAssertTrue(
            MacAppPathValidator.shouldPromptMoveToApplications(
                bundlePath: "/private/var/folders/xx/AppTranslocation/ABC/d/TsubasaX.app",
                homeDirectory: "/Users/test"
            )
        )
        XCTAssertTrue(
            MacAppPathValidator.shouldPromptMoveToApplications(
                bundlePath: "/Users/test/Downloads/TsubasaX.app",
                homeDirectory: "/Users/test"
            )
        )
        XCTAssertFalse(
            MacAppPathValidator.shouldPromptMoveToApplications(
                bundlePath: "/Applications/TsubasaX.app",
                homeDirectory: "/Users/test"
            )
        )
    }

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
                let reply = if method == "stop_core" {
                    #"{"version":1,"id":\#(reqID),"result":{"status":"ok","data":{"type":"core_lifecycle","value":{"state":"stopped","core_pid":null,"started_at_ms":null}}}}"#
                } else {
                    TestUnixSocketServer.replyJSON(method: method, reqID: reqID)
                }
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

private enum TestUnixSocketServer {
    static func bind(path: String) throws -> Int32 {
        unlink(path)
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        withUnsafeMutableBytes(of: &addr.sun_path) { buf in
            buf.initializeMemory(as: UInt8.self, repeating: 0)
            for idx in bytes.indices {
                buf[idx] = bytes[idx]
            }
        }
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
        guard rc == 0, Darwin.listen(fd, 4) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }
        return fd
    }

    static func readFrame(fd: Int32) -> Data? {
        var header = Data(count: 4)
        let gotHeader = header.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return false }
            return Darwin.recv(fd, base, 4, MSG_WAITALL) == 4
        }
        guard gotHeader, let length = try? TsubasaXIPCFramer.decodeLengthHeader(header) else { return nil }
        var body = Data(count: length)
        let gotBody = body.withUnsafeMutableBytes { buf in
            guard let base = buf.baseAddress else { return false }
            return Darwin.recv(fd, base, length, MSG_WAITALL) == length
        }
        return gotBody ? body : nil
    }

    static func writeAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { buf in
            guard let base = buf.baseAddress else { return }
            _ = Darwin.send(fd, base, data.count, 0)
        }
    }

    static func replyJSON(method: String, reqID: UInt64) -> String {
        if method == "handshake" {
            return """
            {"version":1,"id":\(reqID),"result":{"status":"ok","data":{"type":"handshake_ack",\
            "value":{"helper_version":"0.1.0","protocol_version":1,"platform":"macos",\
            "capabilities":["lifecycle"]}}}}
            """
        }
        return """
        {"version":1,"id":\(reqID),"result":{"status":"ok","data":{"type":"pong",\
        "value":{"server_time_ms":1735000000}}}}
        """
    }
}
