import Foundation
import XCTest
@testable import TsubasaXCoreBridge
@testable import TsubasaXShared

final class RemoteLANLocaleWidgetTests: XCTestCase {
    func testAllowRemoteManageAndLANDevicesSSOTEncoding() throws {
        var config = AppConfig()
        config.settings.mesh.enabled = true
        config.settings.mesh.allowRemoteManage = true

        let key = try LANDeviceKeyGenerator.generateKey()
        XCTAssertTrue(key.hasPrefix(LANDeviceKeyGenerator.keyPrefix))
        XCTAssertGreaterThanOrEqual(key.count, 40)

        let device = LANDeviceKey(name: "apple-tv", key: key, enabled: true)
        config.settings.desktopNetwork.allowLAN = true
        config.settings.desktopNetwork.lanDevices = [device]
        config.settings.desktopNetwork.lanAllowCIDRs = ["192.168.50.0/24"]

        // macOS forwards allow_remote_manage and lan_devices when allow_lan is enabled.
        let macReq = CoreSSOTProfileRequest.from(config: config, options: ProfileRenderOptions(isIOS: false))
        let macRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(macReq)) as? [String: Any]
        )
        let macMesh = try XCTUnwrap(macRoot["mesh"] as? [String: Any])
        XCTAssertEqual(macMesh["allow_remote_manage"] as? Bool, true)
        let lanDevices = try XCTUnwrap(macRoot["lan_devices"] as? [[String: Any]])
        XCTAssertEqual(lanDevices.count, 1)
        XCTAssertEqual(lanDevices.first?["name"] as? String, "apple-tv")
        XCTAssertEqual(lanDevices.first?["key"] as? String, key)
        XCTAssertEqual(macRoot["lan_allow_cidrs"] as? [String], ["192.168.50.0/24"])

        // iOS must keep allow_remote_manage = false and omit lan_devices.
        let iosReq = CoreSSOTProfileRequest.from(config: config, options: ProfileRenderOptions(isIOS: true))
        let iosRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(iosReq)) as? [String: Any]
        )
        let iosMesh = try XCTUnwrap(iosRoot["mesh"] as? [String: Any])
        XCTAssertEqual(iosMesh["allow_remote_manage"] as? Bool, false)
        XCTAssertNil(iosRoot["lan_devices"])

        // When allowLAN is false on macOS, lan_devices must be omitted.
        config.settings.desktopNetwork.allowLAN = false
        let macNoLAN = CoreSSOTProfileRequest.from(config: config, options: ProfileRenderOptions(isIOS: false))
        XCTAssertNil(macNoLAN.lanDevices)

        let socksURI = LANDeviceKeyGenerator.proxyURI(
            scheme: "socks5",
            host: "192.168.1.10",
            port: 7890,
            device: device
        )
        XCTAssertEqual(socksURI, "socks5://apple-tv:\(key)@192.168.1.10:7890")

        // Fallback CoreProfileGenerator emits allow_remote_manage, mixed-in users, LAN protection rule, and tuning.
        config.settings.desktopNetwork.allowLAN = true
        config.nodes = [
            TsubasaNode(
                name: "FallbackNode",
                server: "198.51.100.5:15300",
                derivedPSK: String(repeating: "ab", count: 32),
                transport: "udp",
                obfs: true,
                protocolOptions: TsubasaProtocolOptions(noTailRepair: true, autotune: "20m")
            ),
        ]
        let fallbackProfile = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(isIOS: false, meshStateDirectory: "/tmp/mesh")
        )
        let fbRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(fallbackProfile.json.utf8)) as? [String: Any]
        )
        let fbEndpoints = try XCTUnwrap(fbRoot["endpoints"] as? [[String: Any]])
        XCTAssertEqual(fbEndpoints.first?["allow_remote_manage"] as? Bool, true)
        let fbInbounds = try XCTUnwrap(fbRoot["inbounds"] as? [[String: Any]])
        let mixedIn = try XCTUnwrap(fbInbounds.first(where: { ($0["tag"] as? String) == "mixed-in" }))
        let users = try XCTUnwrap(mixedIn["users"] as? [[String: Any]])
        XCTAssertEqual(users.first?["username"] as? String, "apple-tv")
        let fbRoute = try XCTUnwrap(fbRoot["route"] as? [String: Any])
        let fbRules = try XCTUnwrap(fbRoute["rules"] as? [[String: Any]])
        XCTAssertTrue(fbRules.contains {
            ($0["action"] as? String) == "reject"
                && ($0["invert"] as? Bool) == true
                && (($0["source_ip_cidr"] as? [String])?.contains("192.168.50.0/24") == true)
        })
        let fbOutbounds = try XCTUnwrap(fbRoot["outbounds"] as? [[String: Any]])
        let tsubasaOut = try XCTUnwrap(fbOutbounds.first(where: { ($0["type"] as? String) == "tsubasa" }))
        XCTAssertEqual(tsubasaOut["no_tail_repair"] as? Bool, true)
        XCTAssertEqual(tsubasaOut["autotune"] as? String, "20m")
    }

    func testLANKeyRedactionAndDiagnosticBundleSafety() throws {
        let secret = "txlan_AbCdEfGhIjKlMnOpQrStUvWxYz0123456789"
        let upperSecret = "TXLAN_9876543210ZyXwVuTsRqPoNmLkJiHgFeDcBa"
        let raw = "auth failed key=\(secret) backup=\(upperSecret) socks5://tv:\(secret)@192.168.1.2:7890"
        let redacted = TsubasaXLogging.redactText(raw)
        XCTAssertFalse(redacted.contains("AbCdEfGhIj"))
        XCTAssertFalse(redacted.contains("9876543210"))
        XCTAssertTrue(redacted.contains("txlan_[REDACTED]"))
        XCTAssertTrue(redacted.contains("TXLAN_[REDACTED]"))
        XCTAssertEqual(TsubasaXLogging.redactText(redacted), redacted)
        XCTAssertTrue(TsubasaXLogging.isSensitiveKey("lan_key"))
        XCTAssertTrue(TsubasaXLogging.isSensitiveKey("socksKey"))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let logStore = TsubasaXRollingLogStore(directory: tmpDir.appendingPathComponent("logs", isDirectory: true))
        logStore.append(TsubasaXLogEntry(level: "warn", component: "test", event: "lan", message: raw))
        var cfg = AppConfig()
        cfg.settings.desktopNetwork.allowLAN = true
        cfg.settings.desktopNetwork.lanDevices = [LANDeviceKey(name: "tv", key: secret)]
        let bundleURL = try DiagnosticBundleBuilder.buildRedactedBundle(
            input: DiagnosticBundleInput(
                config: cfg,
                environment: DiagnosticEnvironmentInfo(appVersion: "1.0", osVersion: "15.0", coreVersion: "1.0"),
                statusSnapshot: nil,
                crashHistory: CrashHistoryRecord(),
                appLogStore: logStore,
                extensionLogTail: raw
            ),
            outputDirectory: tmpDir.appendingPathComponent("diag", isDirectory: true)
        )
        let bundleText = try String(contentsOf: bundleURL, encoding: .utf8)
        XCTAssertTrue(bundleText.contains("LANDevices: 1"))
        XCTAssertFalse(bundleText.contains("AbCdEfGhIj"))
    }

    func testMeshRemoteControlClientAndForbiddenMapping() async throws {
        let transport = MockRemoteMeshTransport()
        let client = MeshControlClient(transport: transport)

        let status = try await client.fetchRemoteStatus(nodeName: "tokyo")
        XCTAssertTrue(status.running)
        XCTAssertTrue(status.allowRemoteManage)
        XCTAssertEqual(status.activeConnections, 7)
        XCTAssertEqual(status.primarySelectedOutbound, "JP-1")
        XCTAssertEqual(transport.lastPath, "/tsubasax/mesh/remote/tokyo/status")

        let proxies = try await client.fetchRemoteProxies(nodeName: "tokyo")
        XCTAssertEqual(proxies.groups.first?.now, "JP-1")
        XCTAssertEqual(transport.lastPath, "/tsubasax/mesh/remote/tokyo/proxies")

        let conns = try await client.fetchRemoteConnections(nodeName: "tokyo")
        XCTAssertEqual(conns.activeConnections, 7)
        XCTAssertEqual(transport.lastPath, "/tsubasax/mesh/remote/tokyo/connections")

        let switched = try await client.switchRemoteOutbound(
            nodeName: "tokyo",
            request: MeshRemoteSwitchRequest(group: "默认出站", target: "JP-2")
        )
        XCTAssertTrue(switched.switched)
        XCTAssertTrue(switched.confirmed)
        XCTAssertEqual(transport.lastPath, "/tsubasax/mesh/remote/tokyo/switch")

        transport.failForbidden = true
        do {
            _ = try await client.fetchRemoteStatus(nodeName: "locked")
            XCTFail("expected remoteManageDisabled error")
        } catch MeshControlClientError.remoteManageDisabled {
            // Expected.
        }
    }

    func testTrilingualStringsAndWidgetSnapshotStore() throws {
        for key in AppStringKey.allCases {
            XCTAssertFalse(AppStrings.text(key, language: .zhCN).isEmpty)
            XCTAssertFalse(AppStrings.text(key, language: .en).isEmpty)
            XCTAssertFalse(AppStrings.text(key, language: .ja).isEmpty)
        }
        XCTAssertEqual(AppStrings.text(.meshRemoteDisabled, language: .zhCN), "对方未开启远程管理")
        XCTAssertEqual(
            AppStrings.text(.meshRemoteDisabled, language: .en),
            "Remote management is disabled on this peer"
        )
        XCTAssertEqual(AppStrings.text(.meshRemoteDisabled, language: .ja), "相手側でリモート管理が無効です")

        XCTAssertEqual(
            AppStrings.nodeLookSummary(look: "quic", sni: "", language: .zhCN),
            "QUIC 伪装（自动选站）"
        )
        XCTAssertEqual(
            AppStrings.nodeLookSummary(look: "quic", sni: "", language: .en),
            "QUIC Mimic (Auto Site)"
        )
        XCTAssertEqual(
            AppStrings.nodeLookSummary(look: "quic", sni: "", language: .ja),
            "QUIC 偽装（自動選択）"
        )
        XCTAssertEqual(
            AppStrings.nodeLookSummary(look: "tls", sni: "   ", language: .zhCN),
            "TLS 伪装（自动选站）"
        )
        XCTAssertEqual(
            AppStrings.nodeLookSummary(look: "quic", sni: "cdn.example.com", language: .en),
            "QUIC Mimic · cdn.example.com"
        )
        XCTAssertNil(AppStrings.nodeLookSummary(look: "", sni: "cdn.example.com", language: .zhCN))

        let decodedJa = try JSONDecoder().decode(AppLanguage.self, from: Data("\"ja\"".utf8))
        XCTAssertEqual(decodedJa, .ja)
        let decodedLegacyZH = try JSONDecoder().decode(AppLanguage.self, from: Data("\"zh-cn\"".utf8))
        XCTAssertEqual(decodedLegacyZH, .zhCN)

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let store = AppGroupWidgetSnapshotStore(fileURL: tmpDir.appendingPathComponent("widget-status.json"))
        let snap = WidgetStatusSnapshot(
            state: .connected,
            outboundMode: .rule,
            selectedNode: "Tokyo",
            isMeshOnly: false,
            activeConnections: 12,
            uploadRateBytesPerSec: 2048,
            downloadRateBytesPerSec: 8192,
            activeLatencyMs: 42,
            meshOnlineCount: 2,
            meshTotalCount: 3
        )
        try store.save(snap)
        let loaded = try XCTUnwrap(store.load())
        XCTAssertEqual(loaded.state, .connected)
        XCTAssertEqual(loaded.selectedNode, "Tokyo")
        XCTAssertEqual(loaded.activeConnections, 12)
        XCTAssertEqual(loaded.activeLatencyMs, 42)
        XCTAssertEqual(loaded.meshOnlineCount, 2)
        XCTAssertEqual(loaded.meshTotalCount, 3)
        XCTAssertEqual(loaded.meshSummaryText, "组网 2/3 在线")
        XCTAssertEqual(loaded.controlCenterSubtitle, "已连接 · 规则")
        XCTAssertTrue(loaded.isConnected)
    }
}

extension RemoteLANLocaleWidgetTests {
    func testWidgetSnapshotLegacyDecode() throws {
        let legacyJSON = Data(
            """
            {"state":"connected","outboundMode":"global","selectedNode":"HK-1","isMeshOnly":false,
            "activeConnections":4,"uploadRateBytesPerSec":100,"downloadRateBytesPerSec":200,
            "updatedAt":"2026-01-01T00:00:00Z"}
            """.utf8
        )
        let decoded = try AtomicFileStore.makeDefaultDecoder().decode(WidgetSnapshot.self, from: legacyJSON)
        XCTAssertEqual(decoded.state, .connected)
        XCTAssertEqual(decoded.outboundMode, .global)
        XCTAssertNil(decoded.activeLatencyMs)
        XCTAssertEqual(decoded.meshOnlineCount, 0)
        XCTAssertEqual(decoded.meshTotalCount, 0)
        XCTAssertNil(decoded.meshSummaryText)
        XCTAssertEqual(decoded.controlCenterSubtitle, "已连接 · 全局")
    }

    func testWidgetReloadDebounce() {
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let base = WidgetStatusSnapshot(
            state: .connected,
            outboundMode: .rule,
            selectedNode: "Tokyo",
            activeLatencyMs: 40,
            meshOnlineCount: 1,
            meshTotalCount: 2,
            updatedAt: t0
        )
        let minorJitter = WidgetStatusSnapshot(
            state: .connected,
            outboundMode: .rule,
            selectedNode: "Tokyo",
            uploadRateBytesPerSec: 99999,
            activeLatencyMs: 45,
            meshOnlineCount: 1,
            meshTotalCount: 2,
            updatedAt: t0.addingTimeInterval(5)
        )
        XCTAssertFalse(
            WidgetReloadDecision.shouldReloadTimelines(
                previous: base,
                current: minorJitter,
                lastReloadAt: t0,
                now: t0.addingTimeInterval(5)
            )
        )
        let bigJump = WidgetStatusSnapshot(
            state: .connected,
            outboundMode: .rule,
            selectedNode: "Tokyo",
            activeLatencyMs: 80,
            meshOnlineCount: 1,
            meshTotalCount: 2,
            updatedAt: t0.addingTimeInterval(10)
        )
        XCTAssertFalse(
            WidgetReloadDecision.shouldReloadTimelines(
                previous: base,
                current: bigJump,
                lastReloadAt: t0,
                now: t0.addingTimeInterval(10)
            )
        )
        XCTAssertTrue(
            WidgetReloadDecision.shouldReloadTimelines(
                previous: base,
                current: bigJump,
                lastReloadAt: t0,
                now: t0.addingTimeInterval(65)
            )
        )
        let modeSwitched = WidgetStatusSnapshot(
            state: .connected,
            outboundMode: .direct,
            selectedNode: "Tokyo",
            activeLatencyMs: nil,
            meshOnlineCount: 1,
            meshTotalCount: 2,
            updatedAt: t0.addingTimeInterval(2)
        )
        XCTAssertTrue(
            WidgetReloadDecision.shouldReloadTimelines(
                previous: base,
                current: modeSwitched,
                lastReloadAt: t0,
                now: t0.addingTimeInterval(2)
            )
        )
    }
}

private final class MockRemoteMeshTransport: MeshControlTransport, @unchecked Sendable {
    var lastPath = ""
    var failForbidden = false

    func sendMeshControl(method _: String, path: String, body _: Data?) async throws -> Data {
        lastPath = path
        if failForbidden {
            throw MeshControlClientError.transport("HTTP 403 Forbidden: remote manage disabled")
        }
        if path.hasSuffix("/status") {
            return Data(
                """
                {"configured":true,"running":true,"allow_remote_manage":true,"version":"0.1.0",
                "self_name":"tokyo","active_connections":7,"upload_total":1024,"download_total":2048,
                "groups":[{"tag":"默认出站","now":"JP-1"}],"pending_commit_id":""}
                """
                .utf8
            )
        }
        if path.hasSuffix("/proxies") {
            return Data(
                "{\"groups\":[{\"tag\":\"默认出站\",\"type\":\"selector\",\"display_type\":\"手动选择\","
                    .appending("\"now\":\"JP-1\",\"all\":[\"JP-1\",\"JP-2\"],\"udp\":true}]}")
                    .utf8
            )
        }
        if path.hasSuffix("/connections") {
            return Data("{\"total_count\":7,\"active_connections\":7,\"connections\":[]}".utf8)
        }
        return Data(
            "{\"switched\":true,\"confirmed\":true,\"rolled_back\":false,\"commit_id\":\"c1\",\"target\":\"JP-2\"}"
                .utf8
        )
    }
}
