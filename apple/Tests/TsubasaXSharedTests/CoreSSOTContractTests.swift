import Foundation
import XCTest
@testable import TsubasaXCoreBridge
@testable import TsubasaXDesktopCore
@testable import TsubasaXShared

final class CoreSSOTContractTests: XCTestCase {
    private let samplePSK = String(repeating: "ab", count: 32)
    private let samplePin = String(repeating: "01", count: 32)

    func testNodeDTOAndResponsesMatchGoSchema() throws {
        let goNodeJSON = """
        {
          "name": "Tokyo-01",
          "server": "edge.example.com:443",
          "password": "secret-pass",
          "transport": "auto",
          "obfs": true,
          "obfs_prefix": "",
          "sni": "edge.example.com",
          "pin": "\(samplePin)",
          "look": "",
          "via": ""
        }
        """
        let dto = try JSONDecoder().decode(CoreSSOTNodeDTO.self, from: Data(goNodeJSON.utf8))
        XCTAssertEqual(dto.name, "Tokyo-01")
        XCTAssertEqual(dto.server, "edge.example.com:443")
        XCTAssertEqual(dto.password, "secret-pass")
        XCTAssertEqual(dto.transport, "auto")
        XCTAssertTrue(dto.obfs)
        XCTAssertEqual(dto.obfsPrefix, "")
        XCTAssertEqual(dto.sni, "edge.example.com")
        XCTAssertEqual(dto.pin, samplePin)
        XCTAssertNil(dto.hello)

        let minimalJSON = """
        {"name":"SG","server":"198.51.100.2:443","password":"pw",\
        "transport":"tcp","obfs":false,"obfs_prefix":""}
        """
        let minimal = try JSONDecoder().decode(CoreSSOTNodeDTO.self, from: Data(minimalJSON.utf8))
        XCTAssertNil(minimal.sni)
        XCTAssertNil(minimal.pin)
        XCTAssertNil(minimal.look)
        XCTAssertNil(minimal.hello)
        XCTAssertNil(minimal.via)
        XCTAssertEqual(minimal.toParsedTsubasaURI().transport, "tcp")

        let subJSON = "{\"nodes\":[\(minimalJSON)]}"
        let sub = try JSONDecoder().decode(CoreSSOTSubscriptionResponse.self, from: Data(subJSON.utf8))
        XCTAssertEqual(sub.nodes.count, 1)
        XCTAssertEqual(sub.nodes.first?.name, "SG")

        let fmtJSON = "{\"uri\":\"tsubasa://pw@198.51.100.2:443?transport=tcp#SG\"}"
        let fmt = try JSONDecoder().decode(CoreSSOTFormatURIResponse.self, from: Data(fmtJSON.utf8))
        XCTAssertEqual(fmt.uri, "tsubasa://pw@198.51.100.2:443?transport=tcp#SG")

        let encoded = try JSONEncoder().encode(CoreSSOTNodeDTO(parsed: dto.toParsedTsubasaURI()))
        let encodedObj = try XCTUnwrap(JSONSerialization.jsonObject(with: encoded) as? [String: Any])
        XCTAssertEqual(encodedObj["obfs_prefix"] as? String, "")
        XCTAssertEqual(encodedObj["sni"] as? String, "edge.example.com")
        XCTAssertEqual(encodedObj["pin"] as? String, samplePin)
        XCTAssertNil(encodedObj["look"])
        XCTAssertNil(encodedObj["hello"])
        XCTAssertNil(encodedObj["via"])
    }

    func testIOSProfileRequestEncodesGoSchema() throws {
        let (config, options) = makeIOSFixture()
        let root = try encodeToDictionary(CoreSSOTProfileRequest.from(config: config, options: options))

        XCTAssertEqual(root["platform"] as? String, "ios")
        XCTAssertEqual(root["inbound_mode"] as? String, "tun")
        XCTAssertEqual(root["outbound_mode"] as? String, "Rule")
        XCTAssertEqual(root["cache_file_path"] as? String, "cache.db")
        XCTAssertEqual(root["ruleset_dir"] as? String, "/var/shared/rulesets")
        XCTAssertEqual(root["oom_memory_limit_mb"] as? Int, TsubasaXConstants.extensionMemoryHardLimitMiB)
        XCTAssertEqual(root["oom_safety_margin_mb"] as? Int, TsubasaXConstants.extensionMemorySafetyMarginMiB)
        XCTAssertNil(root["mixed_port"])

        let nodes = try XCTUnwrap(root["nodes"] as? [[String: Any]])
        XCTAssertEqual(nodes.first?["psk"] as? String, samplePSK)
        XCTAssertEqual(nodes.first?["password"] as? String, "auto-pw")
        XCTAssertNil(nodes.first?["obfs_prefix"])
        XCTAssertNil(nodes.first?["hello"])
        XCTAssertEqual(nodes.last?["look"] as? String, "quic")
        XCTAssertEqual(nodes.last?["hello"] as? String, "browser")

        let groups = try XCTUnwrap(root["custom_groups"] as? [[String: Any]])
        XCTAssertEqual(groups.first?["type"] as? String, "urltest")
        XCTAssertEqual(groups.first?["tolerance"] as? Int, 60)
        XCTAssertEqual(groups.first?["interrupt_exist_connections"] as? Bool, true)

        let rules = try XCTUnwrap(root["user_rules"] as? [[String: Any]])
        XCTAssertEqual(rules.first?["kind"] as? String, "DOMAIN-SUFFIX")
        XCTAssertEqual(rules.first?["pattern"] as? String, "openai.com")
        XCTAssertEqual(rules.last?["reject"] as? Bool, true)

        let dns = try XCTUnwrap(root["dns"] as? [String: Any])
        XCTAssertEqual(dns["disable_fakeip"] as? Bool, false)
        XCTAssertEqual(dns["fakeip_v4_range"] as? String, TsubasaXConstants.defaultFakeIPv4)
        XCTAssertEqual(dns["fakeip_v6_range"] as? String, TsubasaXConstants.defaultFakeIPv6)
        XCTAssertEqual(dns["remote_protocol"] as? String, "doh")
        XCTAssertEqual(dns["direct_protocol"] as? String, "doh")
        XCTAssertEqual(dns["bootstrap_server"] as? String, "223.5.5.5")
        XCTAssertEqual(dns["enable_ipv6"] as? Bool, true)

        let tun = try XCTUnwrap(root["tun"] as? [String: Any])
        XCTAssertEqual(tun["include_all_networks"] as? Bool, true)
        XCTAssertEqual(tun["conservative_mtu"] as? Bool, true)
        XCTAssertEqual(tun["mtu"] as? Int, Int(TsubasaXConstants.conservativeTunMTU))
        XCTAssertEqual(tun["ipv4_address"] as? String, TsubasaXConstants.defaultTunIPv4)
    }

    func testMacOSAndDelayProbeEncodeGoSchema() throws {
        let node = TsubasaNode(name: "JP-TCP", server: "198.51.100.20:443", transport: "tcp")
        let quicNode = TsubasaNode(
            name: "Edge-QUIC",
            server: "198.51.100.11:443",
            derivedPSK: samplePSK,
            transport: "udp",
            sni: "cdn.example.com",
            look: "quic",
            hello: "browser"
        )
        var config = AppConfig()
        config.nodes = [node, quicNode]
        config.settings.desktopNetwork.mixedPort = 17890
        config.settings.desktopNetwork.allowLAN = true
        config.settings.desktopNetwork.excludeLocalAndContinuityInTUN = true
        config.settings.desktopNetwork.tunStrictRoute = false

        let macReq = CoreSSOTProfileRequest.from(
            config: config,
            options: ProfileRenderOptions(
                isIOS: false,
                cacheFilePath: "cache.db",
                rulesetDirectory: nil,
                nodeSecrets: [node.id: NodeSecretCredentials(password: "tcp-pw")]
            )
        )
        let macRoot = try encodeToDictionary(macReq)
        XCTAssertEqual(macRoot["platform"] as? String, "macos")
        XCTAssertEqual(macRoot["inbound_mode"] as? String, "both")
        XCTAssertEqual(macRoot["mixed_port"] as? Int, 17890)
        XCTAssertEqual(macRoot["allow_lan"] as? Bool, true)
        XCTAssertNil(macRoot["ruleset_dir"])
        XCTAssertNil(macRoot["oom_memory_limit_mb"])
        let tun = try XCTUnwrap(macRoot["tun"] as? [String: Any])
        XCTAssertEqual(tun["exclude_local_and_continuity"] as? Bool, true)
        XCTAssertEqual(tun["strict_route"] as? Bool, false)
        XCTAssertEqual(tun["stack"] as? String, "mixed")

        let probeNode = CoreSSOTAppNodeInput(
            name: "JP-TCP",
            server: "198.51.100.20:443",
            password: "tcp-pw",
            transport: "tcp"
        )
        let probeReq = CoreSSOTDelayProbeRequest(
            platform: "macos",
            nodes: [probeNode],
            targetNodes: ["JP-TCP"],
            controlAddr: "127.0.0.1:19090",
            bearerToken: "tok",
            enableIPv6: false,
            urlTestURL: TsubasaXConstants.defaultURLTest
        )
        let probeRoot = try encodeToDictionary(probeReq)
        XCTAssertEqual(probeRoot["platform"] as? String, "macos")
        XCTAssertEqual(probeRoot["target_nodes"] as? [String], ["JP-TCP"])
        XCTAssertEqual(probeRoot["control_addr"] as? String, "127.0.0.1:19090")
        XCTAssertEqual(probeRoot["bearer_token"] as? String, "tok")
        XCTAssertEqual(probeRoot["enable_ipv6"] as? Bool, false)
        XCTAssertEqual(probeRoot["url_test_url"] as? String, TsubasaXConstants.defaultURLTest)

        let respJSON = "{\"config_json\":\"{\\\"log\\\":{}}\",\"server_hosts\":[\"198.51.100.20\"]}"
        let decodedResp = try JSONDecoder().decode(CoreSSOTProfileResponse.self, from: Data(respJSON.utf8))
        XCTAssertEqual(decodedResp.configJSON, "{\"log\":{}}")
        XCTAssertEqual(decodedResp.serverHosts, ["198.51.100.20"])

        let emptyHostsResp = try JSONDecoder().decode(
            CoreSSOTProfileResponse.self,
            from: Data("{\"config_json\":\"{}\"}".utf8)
        )
        XCTAssertEqual(emptyHostsResp.serverHosts, [])
    }

    func testDelayProbeFactoryFiltersActiveNodesAndForwardsOptions() {
        var factoryConfig = AppConfig()
        let activeNode = TsubasaNode(name: "Active", server: "198.51.100.30:443", derivedPSK: samplePSK)
        let disabledNode = TsubasaNode(
            name: "Disabled",
            server: "198.51.100.31:443",
            derivedPSK: samplePSK,
            enabled: false
        )
        factoryConfig.nodes = [activeNode, disabledNode]
        factoryConfig.settings.dns.enableIPv6 = true
        let builtProbe = CoreSSOTDelayProbeRequest.from(
            config: factoryConfig,
            nodeSecrets: [activeNode.id: NodeSecretCredentials(password: "pw-1")],
            options: CoreSSOTDelayProbeOptions(
                targetNodes: [" Active ", ""],
                controlAddr: "",
                bearerToken: "   ",
                platform: "ios"
            )
        )
        XCTAssertEqual(builtProbe.platform, "ios")
        XCTAssertEqual(builtProbe.nodes.map(\.name), ["Active"])
        XCTAssertEqual(builtProbe.nodes.first?.password, "pw-1")
        XCTAssertEqual(builtProbe.targetNodes, ["Active"])
        XCTAssertNil(builtProbe.bearerToken)
        XCTAssertEqual(builtProbe.enableIPv6, true)
    }

    private func makeIOSFixture() -> (AppConfig, ProfileRenderOptions) {
        let node = TsubasaNode(
            name: "Edge-Auto",
            server: "198.51.100.10:443",
            derivedPSK: samplePSK,
            derivedViaPSK: "",
            transport: "auto",
            obfs: true,
            obfsPrefix: "",
            sni: "edge.example.com",
            pin: samplePin,
            hello: "browser"
        )
        let quicNode = TsubasaNode(
            name: "Edge-QUIC",
            server: "198.51.100.11:443",
            derivedPSK: samplePSK,
            transport: "udp",
            sni: "cdn.example.com",
            look: "quic",
            hello: "browser"
        )
        var config = AppConfig()
        config.nodes = [node, quicNode]
        config.selectedMembers = [TsubasaXConstants.groupDefault: "Edge-Auto"]
        config.customGroups = [
            CustomGroupConfig(
                tag: "Streaming",
                groupType: .urltest,
                outbounds: ["Edge-Auto"],
                url: "https://example.com/204",
                interval: "5m",
                toleranceMS: 60,
                interruptExistConnections: true
            ),
        ]
        config.userRules = [
            UserRule(kind: .domainSuffix, pattern: "openai.com", outbound: "Streaming"),
            UserRule(kind: .domain, pattern: "ads.example", outbound: "block", reject: true),
        ]
        config.settings.outboundMode = .rule
        config.settings.dns.bootstrapServer = "223.5.5.5"
        config.settings.dns.enableIPv6 = true
        config.settings.mobileNetwork.includeAllNetworks = true
        config.settings.mobileNetwork.conservativeMTU = true
        let options = ProfileRenderOptions(
            isIOS: true,
            cacheFilePath: "cache.db",
            rulesetDirectory: "/var/shared/rulesets",
            nodeSecrets: [node.id: NodeSecretCredentials(password: "auto-pw", viaPassword: "")]
        )
        return (config, options)
    }

    private func encodeToDictionary(_ value: some Encodable) throws -> [String: Any] {
        let data = try JSONEncoder().encode(value)
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }
}

final class CoreSSOTBridgeTests: XCTestCase {
    private let samplePSK = String(repeating: "ab", count: 32)

    func testBridgeDelegatesAndFallsBack() throws {
        let uriResp = """
        {"name":"GoNode","server":"198.51.100.1:443","password":"pw",\
        "transport":"tcp","obfs":false,"obfs_prefix":""}
        """
        let subResp = """
        {"nodes":[{"name":"SubNode","server":"198.51.100.2:443","password":"pw",\
        "transport":"udp","obfs":false,"obfs_prefix":""}]}
        """
        let mock = MockSSOTRuntime(
            profileResponse: "{\"config_json\":\"{\\\"source\\\":\\\"go\\\"}\",\"server_hosts\":[\"198.51.100.1\"]}",
            uriResponse: uriResp,
            subResponse: subResp,
            formatResponse: "{\"uri\":\"tsubasa://pw@198.51.100.1:443?transport=tcp#GoNode\"}"
        )

        var config = AppConfig()
        config.nodes = [TsubasaNode(name: "GoNode", server: "198.51.100.1:443", derivedPSK: samplePSK)]

        let profile = try CoreSSOTBridge.generateProfile(
            config: config,
            options: ProfileRenderOptions(isIOS: true),
            runtime: mock
        )
        XCTAssertEqual(profile.json, "{\"source\":\"go\"}")
        XCTAssertEqual(profile.serverHosts, ["198.51.100.1"])

        let parsed = try CoreSSOTBridge.parseURI("tsubasa://pw@198.51.100.1:443?transport=tcp#GoNode", runtime: mock)
        XCTAssertEqual(parsed.name, "GoNode")
        XCTAssertEqual(parsed.transport, "tcp")

        let sub = try CoreSSOTBridge.parseSubscription(Data("placeholder".utf8), runtime: mock)
        XCTAssertEqual(sub.map(\.name), ["SubNode"])

        let validated = try CoreSSOTBridge.validateNode(parsed, runtime: mock)
        XCTAssertEqual(validated.name, "GoNode")

        let formatted = try CoreSSOTBridge.formatURI(parsed, runtime: mock)
        XCTAssertEqual(formatted, "tsubasa://pw@198.51.100.1:443?transport=tcp#GoNode")

        // Missing tsubasax-core binary or unavailable xcframework falls back cleanly to pure Swift.
        let missingCLI = CoreCLISSOTRuntime(executableURL: URL(fileURLWithPath: "/nonexistent/tsubasax-core"))
        let fallbackProfile = try CoreSSOTBridge.generateProfile(
            config: config,
            options: ProfileRenderOptions(isIOS: true),
            runtime: missingCLI
        )
        XCTAssertEqual(fallbackProfile.serverHosts, ["198.51.100.1"])
        let fallbackParsed = try CoreSSOTBridge.parseURI(
            "tsubasa://pw@198.51.100.1:443?transport=tcp#Fallback",
            runtime: UnavailableCoreRuntime()
        )
        XCTAssertEqual(fallbackParsed.name, "Fallback")
        XCTAssertEqual(fallbackParsed.transport, "tcp")
    }

    func testValidateNodeFallbackNormalizesAutoObfsAndHello() throws {
        let quicHelloJSON = """
        {"name":"QUIC","server":"edge.example.com:443","password":"pw","transport":"udp",\
        "obfs":false,"obfs_prefix":"","sni":"cdn.example.com","look":"quic","hello":"browser"}
        """
        let quicDTO = try JSONDecoder().decode(CoreSSOTNodeDTO.self, from: Data(quicHelloJSON.utf8))
        XCTAssertEqual(quicDTO.look, "quic")
        XCTAssertEqual(quicDTO.hello, "browser")
        let encodedQUIC = try JSONEncoder().encode(CoreSSOTNodeDTO(parsed: quicDTO.toParsedTsubasaURI()))
        let encodedQUICObj = try XCTUnwrap(JSONSerialization.jsonObject(with: encodedQUIC) as? [String: Any])
        XCTAssertEqual(encodedQUICObj["look"] as? String, "quic")
        XCTAssertEqual(encodedQUICObj["hello"] as? String, "browser")

        let validatedAutoObfs = try CoreSSOTBridge.validateNode(
            ParsedTsubasaURI(
                name: "AutoObfs",
                server: "198.51.100.1:443",
                password: "pw",
                transport: "udp",
                obfs: true,
                obfsPrefix: ""
            ),
            runtime: UnavailableCoreRuntime()
        )
        XCTAssertTrue(validatedAutoObfs.obfs)
        XCTAssertEqual(validatedAutoObfs.obfsPrefix, "")

        let validatedBrowserHello = try CoreSSOTBridge.validateNode(
            ParsedTsubasaURI(
                name: "BrowserHello",
                server: "198.51.100.1:443",
                password: "pw",
                transport: "udp",
                sni: "cdn.example.com",
                look: "quic",
                hello: "browser"
            ),
            runtime: UnavailableCoreRuntime()
        )
        XCTAssertEqual(validatedBrowserHello.hello, "browser")

        let clearedHello = try CoreSSOTBridge.validateNode(
            ParsedTsubasaURI(
                name: "NoLookHello",
                server: "198.51.100.1:443",
                password: "pw",
                transport: "udp",
                look: "",
                hello: "browser"
            ),
            runtime: UnavailableCoreRuntime()
        )
        XCTAssertEqual(clearedHello.hello, "")
    }

    func testSubscriptionFetchErrorRedactsSensitiveURLsAndCredentials() {
        let subToken = "top-secret-sub-token-xyz"
        let badURL = "ftp://sub.example.com/sub/\(subToken)?token=\(subToken)"
        let invalidDesc = SubscriptionFetchError.invalidURL(badURL).localizedDescription
        XCTAssertFalse(invalidDesc.contains(subToken))
        XCTAssertFalse(invalidDesc.contains("sub.example.com"))

        let transportDesc = SubscriptionFetchError.transport(
            "failed to connect https://user:pw-secret@sub.example.com/sub/\(subToken)?token=\(subToken)"
        ).localizedDescription
        XCTAssertFalse(transportDesc.contains("pw-secret"))
        XCTAssertFalse(transportDesc.contains(subToken))
    }

    func testBridgePropagatesRealCoreErrors() {
        var config = AppConfig()
        config.nodes = [TsubasaNode(name: "GoNode", server: "198.51.100.1:443", derivedPSK: samplePSK)]
        let failing = FailingSSOTRuntime()

        XCTAssertThrowsError(
            try CoreSSOTBridge.generateProfile(
                config: config,
                options: ProfileRenderOptions(isIOS: true),
                runtime: failing
            )
        ) { error in
            XCTAssertEqual(error as? CoreBridgeError, .coreFailure("go validation failed"))
        }
        XCTAssertThrowsError(
            try CoreSSOTBridge.parseURI("tsubasa://pw@198.51.100.1:443#A", runtime: failing)
        ) { error in
            XCTAssertEqual(error as? CoreBridgeError, .coreFailure("go validation failed"))
        }
    }
}

private struct MockSSOTRuntime: CoreRuntimeProvider {
    let profileResponse: String
    let uriResponse: String
    let subResponse: String
    let formatResponse: String

    func version() -> String { "mock" }
    func coreVersion() -> String { "mock" }
    func singBoxVersion() -> String { "mock" }
    func deriveTsubasaPSK(password _: String) throws -> String { "" }
    func validateSRS(data _: Data) throws {}
    func ensureBaselineRulesets(directory _: String) throws -> String { "" }
    func checkConfig(_: String) throws {}
    func readMemoryStats() -> MemoryStatsSnapshot { MemoryStatsSnapshot() }
    func freeOSMemory() {}

    func buildCoreProfileJSON(_: String) throws -> String { profileResponse }
    func buildDelayProbeProfileJSON(_: String) throws -> String { profileResponse }
    func parseTsubasaURIJSON(_: String) throws -> String { uriResponse }
    func parseTsubasaSubscriptionJSON(_: Data) throws -> String { subResponse }
    func validateTsubasaNodeJSON(_: String) throws -> String { uriResponse }
    func formatTsubasaURIJSON(_: String) throws -> String { formatResponse }
}

private struct FailingSSOTRuntime: CoreRuntimeProvider {
    private let failure = CoreBridgeError.coreFailure("go validation failed")

    func version() -> String { "fail" }
    func coreVersion() -> String { "fail" }
    func singBoxVersion() -> String { "fail" }
    func deriveTsubasaPSK(password _: String) throws -> String { throw failure }
    func validateSRS(data _: Data) throws {}
    func ensureBaselineRulesets(directory _: String) throws -> String { "" }
    func checkConfig(_: String) throws {}
    func readMemoryStats() -> MemoryStatsSnapshot { MemoryStatsSnapshot() }
    func freeOSMemory() {}

    func buildCoreProfileJSON(_: String) throws -> String { throw failure }
    func buildDelayProbeProfileJSON(_: String) throws -> String { throw failure }
    func parseTsubasaURIJSON(_: String) throws -> String { throw failure }
    func parseTsubasaSubscriptionJSON(_: Data) throws -> String { throw failure }
    func validateTsubasaNodeJSON(_: String) throws -> String { throw failure }
    func formatTsubasaURIJSON(_: String) throws -> String { throw failure }
}
