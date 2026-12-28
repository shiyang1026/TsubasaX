import Foundation
import XCTest
@testable import TsubasaXCoreBridge
@testable import TsubasaXDesktopCore
@testable import TsubasaXShared

final class MeshContractTests: XCTestCase {
    func testSSOTMeshEncodingAndPureMeshStartup() throws {
        var config = AppConfig()
        XCTAssertFalse(config.canStartCore)
        XCTAssertFalse(config.isMeshOnlyMode)

        config.settings.mesh.enabled = true
        config.settings.mesh.exposeLocalPorts = true
        config.settings.mesh.enableDHT = true
        config.settings.mesh.exits = [
            MeshExitConfig(tag: "组网 · tokyo", exitNode: "tokyo", viaNode: "hk", enabled: true),
        ]
        XCTAssertTrue(config.canStartCore)
        XCTAssertTrue(config.isMeshOnlyMode)

        // iOS must force expose_local_ports = false regardless of persisted preference.
        let iosReq = CoreSSOTProfileRequest.from(
            config: config,
            options: ProfileRenderOptions(isIOS: true, meshStateDirectory: "/var/shared/mesh")
        )
        let iosData = try JSONEncoder().encode(iosReq)
        let iosRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: iosData) as? [String: Any])
        let iosMesh = try XCTUnwrap(iosRoot["mesh"] as? [String: Any])
        XCTAssertEqual(iosMesh["enabled"] as? Bool, true)
        XCTAssertEqual(iosMesh["state_dir"] as? String, "/var/shared/mesh")
        XCTAssertEqual(iosMesh["enable_dht"] as? Bool, true)
        XCTAssertEqual(iosMesh["expose_local_ports"] as? Bool, false)
        XCTAssertEqual(iosMesh["allow_mesh_only"] as? Bool, true)
        let iosExits = try XCTUnwrap(iosMesh["exits"] as? [[String: Any]])
        XCTAssertEqual(iosExits.first?["tag"] as? String, "组网 · tokyo")
        XCTAssertEqual(iosExits.first?["exit_node"] as? String, "tokyo")
        XCTAssertEqual(iosExits.first?["via_node"] as? String, "hk")

        // macOS forwards expose_local_ports and explicit enable_dht = false.
        config.settings.mesh.enableDHT = false
        let macReq = CoreSSOTProfileRequest.from(
            config: config,
            options: ProfileRenderOptions(isIOS: false, meshStateDirectory: "/Users/test/mesh")
        )
        let macData = try JSONEncoder().encode(macReq)
        let macRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: macData) as? [String: Any])
        let macMesh = try XCTUnwrap(macRoot["mesh"] as? [String: Any])
        XCTAssertEqual(macMesh["expose_local_ports"] as? Bool, true)
        XCTAssertEqual(macMesh["enable_dht"] as? Bool, false)
    }

    func testPureMeshFallbackProfileInjectsEndpointDNSAndRoute() throws {
        var config = AppConfig()
        config.settings.mesh.enabled = true
        config.settings.mesh.exposeLocalPorts = true
        config.settings.mesh.exits = [
            MeshExitConfig(tag: "Mesh-Tokyo", exitNode: "tokyo"),
        ]

        let rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(isIOS: true, meshStateDirectory: "/shared/mesh")
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.json.utf8)) as? [String: Any])
        let endpoints = try XCTUnwrap(root["endpoints"] as? [[String: Any]])
        XCTAssertEqual(endpoints.first?["type"] as? String, "tsubasa-mesh")
        XCTAssertEqual(endpoints.first?["tag"] as? String, "mesh")
        XCTAssertEqual(endpoints.first?["expose_local_ports"] as? Bool, false)
        XCTAssertEqual(endpoints.first?["enable_dht"] as? Bool, true)

        let dns = try XCTUnwrap(root["dns"] as? [String: Any])
        let dnsRules = try XCTUnwrap(dns["rules"] as? [[String: Any]])
        XCTAssertEqual(dnsRules.first?["domain_suffix"] as? [String], [".internal"])
        XCTAssertEqual(dnsRules.first?["server"] as? String, "mesh-dns")

        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let routeRules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let meshRuleIdx = try XCTUnwrap(
            routeRules.firstIndex { ($0["outbound"] as? String) == "mesh" }
        )
        let hijackIdx = try XCTUnwrap(
            routeRules.firstIndex { ($0["action"] as? String) == "hijack-dns" }
        )
        XCTAssertGreaterThan(meshRuleIdx, hijackIdx)

        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        XCTAssertTrue(outbounds.contains {
            ($0["type"] as? String) == "tsubasa-mesh-exit" && ($0["tag"] as? String) == "Mesh-Tokyo"
        })
    }

    private static let sampleMeshStatusJSON = """
    {
      "configured": true,
      "endpoint": "mesh",
      "running": true,
      "provider_mode": false,
      "low_memory": true,
      "enable_dht": true,
      "primary": {
        "id": "primary",
        "is_share": false,
        "self": "id-self",
        "self_name": "iphone",
        "digest": "abcd",
        "in": true,
        "late": false,
        "inside": ["10.1.2.3/32"],
        "nodes": [
          {
            "id": "id-self", "name": "iphone", "can": "admit,open", "rank": 1, "by": "",
            "inside": "10.1.2.3", "behind": [], "signed_at": [], "at": [],
            "runs": "tsubasax-core dev", "said": 2, "guest": false, "only": null,
            "links": [
              {"to": "id-nas", "name": "nas", "rtt_ms": 14.2, "loss": 0.0, "rate_mbps": 120.0, "via": false},
              {"to": "id-jp", "name": "tokyo", "rtt_ms": 48.6, "loss": 0.0, "rate_mbps": 80.0, "via": true, "by": "hk"}
            ]
          },
          {
            "id": "id-nas", "name": "nas", "can": "open", "rank": 2, "by": "iphone",
            "inside": "10.1.2.4", "behind": ["192.168.1.0/24"], "signed_at": [], "at": [],
            "runs": "tsubasa-tun v313.05", "said": 3, "links": [], "guest": false, "only": null
          },
          {
            "id": "id-jp", "name": "tokyo", "can": "exit,relay", "rank": 2, "by": "iphone",
            "inside": "10.1.2.5", "behind": [], "signed_at": [], "at": [],
            "runs": "tsubasa-tun v313.05", "said": 4, "links": [], "guest": false, "only": null
          }
        ],
        "invitations": [],
        "exits": [{"id": "id-jp", "name": "tokyo", "network": "primary", "relay_eligible": true}]
      },
      "shares": [],
      "exits": [{"id": "id-jp", "name": "tokyo", "network": "primary", "relay_eligible": true}]
    }
    """

    func testDecodeMeshStatusAndThingsMatchGoSchema() throws {
        let status = try JSONDecoder().decode(
            MeshControlStatus.self,
            from: Data(Self.sampleMeshStatusJSON.utf8)
        )
        XCTAssertTrue(status.hasJoinedAnyNetwork)
        let primary = try XCTUnwrap(status.primary)
        XCTAssertTrue(primary.isInNetwork)
        XCTAssertFalse(primary.isLate)
        XCTAssertEqual(primary.selfNode?.runs, "tsubasax-core dev")
        XCTAssertEqual(primary.linkFromSelf(to: "id-nas")?.via, false)
        XCTAssertEqual(primary.linkFromSelf(to: "id-jp")?.via, true)
        let nas = try XCTUnwrap(primary.nodes.first(where: { $0.name == "nas" }))
        let tokyo = try XCTUnwrap(primary.nodes.first(where: { $0.name == "tokyo" }))
        XCTAssertEqual(primary.pathSummary(for: nas), "直连 · 14 ms")
        XCTAssertEqual(primary.pathSummary(for: tokyo), "经 hk 中转 · 49 ms")
        XCTAssertEqual(primary.roleSummary(for: tokyo), "可作出口")
        XCTAssertFalse(primary.roleSummary(for: nas).contains("open"))

        let thingsJSON = """
        {"node":"nas","things":[{"port":8096,"program":"jellyfin","speaks":"http","title":"Jellyfin"}]}
        """
        let things = try JSONDecoder().decode(MeshNodeThingsResponse.self, from: Data(thingsJSON.utf8))
        XCTAssertEqual(things.things.first?.port, 8096)
        XCTAssertEqual(things.things.first?.displayName, "Jellyfin")

        let revokeJSON = "{\"ok\":true,\"with\":[{\"ID\":\"n-2\",\"Name\":\"nas\"}]}"
        let revoked = try JSONDecoder().decode(MeshRevokeResponse.self, from: Data(revokeJSON.utf8))
        XCTAssertTrue(revoked.ok)
        XCTAssertEqual(revoked.with, [MeshRevokedMachine(id: "n-2", name: "nas")])

        let revokeNullJSON = "{\"ok\":true,\"with\":null}"
        let revokedNull = try JSONDecoder().decode(MeshRevokeResponse.self, from: Data(revokeNullJSON.utf8))
        XCTAssertTrue(revokedNull.ok)
        XCTAssertTrue(revokedNull.with.isEmpty)
    }

    func testMeshRedactionAndDiagnosticExclusion() throws {
        let raw = "err tsubasa-owner:ownerSecret123 tsubasa-join:joinSecret456 "
            + "TSUBASA-SHARE:shareSecret789 keep tsubasa-net:publicNetId"
        let redacted = TsubasaXLogging.redactText(raw)
        XCTAssertFalse(redacted.contains("ownerSecret123"))
        XCTAssertFalse(redacted.contains("joinSecret456"))
        XCTAssertFalse(redacted.contains("shareSecret789"))
        XCTAssertTrue(redacted.contains("tsubasa-owner:[REDACTED]"))
        XCTAssertTrue(redacted.contains("tsubasa-join:[REDACTED]"))
        XCTAssertTrue(redacted.contains("TSUBASA-SHARE:[REDACTED]"))
        XCTAssertTrue(redacted.contains("tsubasa-net:publicNetId"))
        XCTAssertEqual(TsubasaXLogging.redactText(redacted), redacted)

        XCTAssertTrue(DiagnosticBundleBuilder.shouldExcludeFromDiagnostics(relativePath: "mesh"))
        XCTAssertTrue(DiagnosticBundleBuilder.shouldExcludeFromDiagnostics(relativePath: "mesh/primary/key"))
        XCTAssertTrue(DiagnosticBundleBuilder.shouldExcludeFromDiagnostics(relativePath: "Shared/MESH/map"))
        XCTAssertFalse(DiagnosticBundleBuilder.shouldExcludeFromDiagnostics(relativePath: "logs/app.jsonl"))

        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let logStore = TsubasaXRollingLogStore(directory: tmpDir.appendingPathComponent("logs", isDirectory: true))
        logStore.append(TsubasaXLogEntry(level: "error", component: "test", event: "mesh", message: raw))
        var cfg = AppConfig()
        cfg.settings.mesh.enabled = true
        let bundleURL = try DiagnosticBundleBuilder.buildRedactedBundle(
            input: DiagnosticBundleInput(
                config: cfg,
                environment: DiagnosticEnvironmentInfo(appVersion: "1.0", osVersion: "18.0", coreVersion: "1.0"),
                statusSnapshot: nil,
                crashHistory: CrashHistoryRecord(),
                appLogStore: logStore,
                extensionLogTail: raw
            ),
            outputDirectory: tmpDir.appendingPathComponent("diag", isDirectory: true)
        )
        let bundleText = try String(contentsOf: bundleURL, encoding: .utf8)
        XCTAssertTrue(bundleText.contains("MeshEnabled: true"))
        XCTAssertFalse(bundleText.contains("ownerSecret123"))
        XCTAssertFalse(bundleText.contains("joinSecret456"))
        XCTAssertFalse(bundleText.contains("shareSecret789"))
    }

    func testMeshControlClientAndPollingPlan() async throws {
        let transport = RecordingMeshTransport()
        let client = MeshControlClient(transport: transport)
        let created = try await client.createNetwork(MeshCreateRequest(name: "mac"))
        XCTAssertEqual(created.ownerKey, "tsubasa-owner:test-key")
        XCTAssertEqual(transport.lastPath, "/tsubasax/mesh/create")
        XCTAssertEqual(transport.lastMethod, "POST")

        let plan = MacPollingCoordinator.plan(
            for: MacPollingVisibility(
                isCoreRunning: true,
                isMainWindowVisible: true,
                activeTab: .machines,
                isMenuBarPopoverOpen: false,
                showMenuBarSpeed: false,
                isLowPowerMode: false,
                isSystemAsleep: false
            )
        )
        XCTAssertEqual(plan.meshPollIntervalMS, 3000)

        let idlePlan = MacPollingCoordinator.plan(
            for: MacPollingVisibility(
                isCoreRunning: true,
                isMainWindowVisible: false,
                activeTab: .machines,
                isMenuBarPopoverOpen: false,
                showMenuBarSpeed: false,
                isLowPowerMode: false,
                isSystemAsleep: false
            )
        )
        XCTAssertNil(idlePlan.meshPollIntervalMS)
    }

    func testRelayCandidatesAndExitRouteSummary() {
        let selfNode = MeshNodeView(id: "id-self", name: "mac", can: "admit,relay")
        let exitNode = MeshNodeView(id: "id-exit", name: "tokyo", can: "exit,relay")
        let validRelay = MeshNodeView(id: "id-hk", name: "hk", can: "relay")
        let nonRelay = MeshNodeView(id: "id-nas", name: "nas", can: "open")
        let guestRelay = MeshNodeView(id: "id-guest", name: "guest1", can: "relay", guest: true)
        let revokedRelay = MeshNodeView(id: "id-old", name: "old-hk", can: "relay,revoked")

        let instance = MeshInstanceView(
            id: "primary",
            selfID: "id-self",
            selfName: "mac",
            nodes: [selfNode, exitNode, validRelay, nonRelay, guestRelay, revokedRelay]
        )
        let candidates = instance.relayCandidates(for: exitNode)
        XCTAssertEqual(candidates.map(\.name), ["hk"])

        let directExit = MeshExitConfig(tag: "组网 · tokyo", exitNode: "tokyo", viaNode: "")
        XCTAssertEqual(directExit.routeSummary, "直连 -> tokyo.internal")

        let relayedExit = MeshExitConfig(tag: "组网 · tokyo", exitNode: "tokyo", viaNode: "hk")
        XCTAssertEqual(relayedExit.routeSummary, "经 hk 中转 -> tokyo.internal")
    }
}

extension MeshContractTests {
    func testMeshNodeNameValidatorAndNormalizationMatchesContract() {
        XCTAssertTrue(MeshNodeNameValidator.isValid("a"))
        XCTAssertTrue(MeshNodeNameValidator.isValid("macbook-pro-1"))
        XCTAssertTrue(MeshNodeNameValidator.isValid(String(repeating: "a", count: 63)))

        XCTAssertEqual(MeshNodeNameValidator.validate(""), .empty)
        XCTAssertEqual(MeshNodeNameValidator.validate(String(repeating: "a", count: 64)), .tooLong(max: 63))
        XCTAssertEqual(MeshNodeNameValidator.validate("iPhone"), .invalidCharacters)
        XCTAssertEqual(MeshNodeNameValidator.validate("Sia的 MacBook Pro"), .invalidCharacters)
        XCTAssertEqual(MeshNodeNameValidator.validate("sia_mac"), .invalidCharacters)
        XCTAssertEqual(MeshNodeNameValidator.validate("-mac"), .invalidHyphenBoundary)
        XCTAssertEqual(MeshNodeNameValidator.validate("mac-"), .invalidHyphenBoundary)

        XCTAssertEqual(MeshNodeNameValidator.normalize("Sia的 MacBook Pro", fallback: "mac"), "sia-macbook-pro")
        XCTAssertEqual(MeshNodeNameValidator.normalize("Sia 's iPhone 17", fallback: "iphone"), "sia-s-iphone-17")
        XCTAssertEqual(MeshNodeNameValidator.normalize("iPhone", fallback: "iphone"), "iphone")
        XCTAssertEqual(
            MeshNodeNameValidator.normalize("vps-01.example.com", fallback: "mac", stripFQDN: true),
            "vps-01"
        )
        XCTAssertEqual(MeshNodeNameValidator.normalize("我的设备", fallback: "ipad"), "ipad")

        let overlong = String(repeating: "a", count: 62) + "-bb"
        let trimmedOverlong = MeshNodeNameValidator.normalize(overlong, fallback: "mac")
        XCTAssertEqual(trimmedOverlong, String(repeating: "a", count: 62))
        XCTAssertTrue(MeshNodeNameValidator.isValid(trimmedOverlong))
        XCTAssertTrue(MeshNodeNameValidator.isValid(MeshNodeNameValidator.defaultMacOSHostName()))
    }

    func testMeshControlErrorParserHandlesContractCodesAndLegacyStrings() {
        let invalidPayload = Data(
            #"{"code":"invalid_node_name","message":"invalid mesh node name","suggestion":"sia-macbook-pro"}"#.utf8
        )
        let invalidErr = MeshControlErrorParser.parseHTTPResponse(statusCode: 400, data: invalidPayload)
        XCTAssertEqual(invalidErr.apiCode, "invalid_node_name")
        XCTAssertEqual(invalidErr.suggestedNodeName, "sia-macbook-pro")
        let invalidDesc = invalidErr.localizedDescription
        XCTAssertTrue(invalidDesc.contains("sia-macbook-pro"))
        XCTAssertFalse(invalidDesc.contains("HTTP"))
        XCTAssertFalse(invalidDesc.contains("{"))

        let codes = [
            "name_conflict",
            "already_joined",
            "not_joined",
            "network_not_found",
            "invalid_join_line",
            "mesh_not_configured",
            "owner_key_required",
            "invalid_request",
            "io_error",
        ]
        for code in codes {
            let body = Data("{\"code\":\"\(code)\",\"message\":\"raw\"}".utf8)
            let parsed = MeshControlErrorParser.parseHTTPResponse(statusCode: 400, data: body)
            XCTAssertEqual(parsed.apiCode, code)
            XCTAssertFalse(parsed.localizedDescription.contains("HTTP"))
            XCTAssertFalse(parsed.localizedDescription.contains("{"))
        }

        let legacyDesktopBody = Data(#"{"message":"invalid mesh node name \"Sia的 MacBook Pro\""}"#.utf8)
        let legacyErr = MeshControlErrorParser.parseHTTPResponse(statusCode: 400, data: legacyDesktopBody)
        XCTAssertEqual(legacyErr.apiCode, "invalid_node_name")
        XCTAssertEqual(legacyErr.suggestedNodeName, "sia-macbook-pro")

        let iosRouteErr = MeshControlErrorParser.classify(
            NSError(
                domain: "test",
                code: 1,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "control route POST \"/tsubasax/mesh/create\" failed with status 400: "
                        + #"{"code":"invalid_node_name","message":"bad","suggestion":"sia-s-iphone-17"}"#,
                ]
            )
        )
        XCTAssertEqual(iosRouteErr.apiCode, "invalid_node_name")
        XCTAssertEqual(iosRouteErr.suggestedNodeName, "sia-s-iphone-17")
        XCTAssertFalse(iosRouteErr.localizedDescription.contains("control route"))
    }

    func testMeshEnabledRemoves10Slash8FromTUNExcludedRoutes() throws {
        let tunSubnet = try XCTUnwrap(IPv4CIDR.parse(TsubasaXConstants.defaultTunIPv4))
        let withoutMesh = IPv4RoutePlanner.excludedPrivateRoutes(
            excludingTunSubnets: [tunSubnet],
            includeMeshSubnet: false
        )
        XCTAssertTrue(withoutMesh.contains(IPv4RoutePlanner.meshInternalSubnet))

        let withMesh = IPv4RoutePlanner.excludedPrivateRoutes(
            excludingTunSubnets: [tunSubnet],
            includeMeshSubnet: true
        )
        XCTAssertFalse(withMesh.contains(IPv4RoutePlanner.meshInternalSubnet))
        XCTAssertTrue(withMesh.contains(IPv4CIDR(network: 0xC0A8_0000, prefixLength: 16)))

        // macOS fallback CoreProfileGenerator must also omit 10.0.0.0/8 when mesh is enabled.
        var config = AppConfig()
        config.settings.mesh.enabled = true
        config.settings.desktopNetwork.excludeLocalAndContinuityInTUN = true
        let rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(isIOS: false, meshStateDirectory: "/tmp/mesh")
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.json.utf8)) as? [String: Any])
        let inbounds = try XCTUnwrap(root["inbounds"] as? [[String: Any]])
        let tun = try XCTUnwrap(inbounds.first(where: { ($0["type"] as? String) == "tun" }))
        let excludes = try XCTUnwrap(tun["route_exclude_address"] as? [String])
        XCTAssertFalse(excludes.contains("10.0.0.0/8"))
        XCTAssertTrue(excludes.contains("192.168.0.0/16"))

        // Legacy SharedRuntimeMetadata omitting meshEnabled must decode as false.
        let legacyMetaJSON = """
        {"generatedAt":0,"outboundMode":"rule","enableIPv6":false,"conservativeMTU":false,
         "includeAllNetworks":false,"excludeLocalNetworks":true,"excludeAPNs":true,
         "excludeCellularServices":true,"serverHosts":[],"tunIPv4":"172.19.0.1/30","tunIPv6":"fdfe:dcba:9876::1/126"}
        """
        let decodedMeta = try JSONDecoder().decode(SharedRuntimeMetadata.self, from: Data(legacyMetaJSON.utf8))
        XCTAssertFalse(decodedMeta.meshEnabled)
    }
}

private final class RecordingMeshTransport: MeshControlTransport, @unchecked Sendable {
    var lastMethod = ""
    var lastPath = ""

    func sendMeshControl(method: String, path: String, body _: Data?) async throws -> Data {
        lastMethod = method
        lastPath = path
        return Data(
            "{\"owner_key\":\"tsubasa-owner:test-key\",\"network\":\"n1\",\"name\":\"mac\",\"self\":\"s1\"}"
                .utf8
        )
    }
}
