import Foundation
import XCTest
@testable import TsubasaXShared

final class CoreProfileGeneratorTests: XCTestCase {
    private let samplePSK = String(repeating: "ab", count: 32)

    func testIOSRequiresPreDerivedPSKAndAppliesLowMemoryGuards() throws {
        var config = AppConfig()
        config.nodes = [
            TsubasaNode(name: "Tokyo", server: "198.51.100.10:15300", derivedPSK: ""),
        ]
        XCTAssertThrowsError(
            try CoreProfileGenerator.generate(config: config, options: ProfileRenderOptions(isIOS: true))
        ) { error in
            XCTAssertEqual(error as? ProfileGeneratorError, .missingDerivedPSK("Tokyo"))
        }

        config.nodes[0].derivedPSK = samplePSK
        let defaultRendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(isIOS: true)
        )
        let defaultRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(defaultRendered.json.utf8)) as? [String: Any]
        )
        let defaultInbounds = try XCTUnwrap(defaultRoot["inbounds"] as? [[String: Any]])
        XCTAssertEqual(defaultInbounds.first?["stack"] as? String, "system")
        let defaultLog = try XCTUnwrap(defaultRoot["log"] as? [String: Any])
        XCTAssertEqual(defaultLog["level"] as? String, "warn")
        let defaultServices = try XCTUnwrap(defaultRoot["services"] as? [[String: Any]])
        XCTAssertEqual(defaultServices.first?["safety_margin"] as? String, "5MB")

        config.settings.mobileNetwork.conservativeMTU = true
        config.settings.mobileNetwork.tunStack = .system
        config.settings.mobileNetwork.includeAllNetworks = true
        config.settings.dns.enableIPv6 = false
        config.settings.logLevel = ""

        let rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(
                isIOS: true,
                cacheFilePath: "/private/caches/cache.db"
            )
        )
        XCTAssertEqual(rendered.serverHosts, ["198.51.100.10"])

        let jsonData = Data(rendered.json.utf8)
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: jsonData) as? [String: Any])

        let renderedLog = try XCTUnwrap(root["log"] as? [String: Any])
        XCTAssertEqual(renderedLog["level"] as? String, "warn")

        let services = try XCTUnwrap(root["services"] as? [[String: Any]])
        XCTAssertEqual(services.first?["type"] as? String, "oom-killer")
        XCTAssertEqual(services.first?["memory_limit"] as? String, "50MB")

        let inbounds = try XCTUnwrap(root["inbounds"] as? [[String: Any]])
        XCTAssertEqual(inbounds.first?["stack"] as? String, "gvisor")
        XCTAssertEqual(inbounds.first?["mtu"] as? Int, 1280)
        let tunAddrs = try XCTUnwrap(inbounds.first?["address"] as? [String])
        XCTAssertEqual(tunAddrs.count, 2)

        let dns = try XCTUnwrap(root["dns"] as? [String: Any])
        XCTAssertEqual(dns["cache_capacity"] as? Int, TsubasaXConstants.defaultIOSDNSCacheCapacity)
        XCTAssertEqual(dns["strategy"] as? String, "ipv4_only")

        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        let rejectIPv6Idx = try XCTUnwrap(
            rules.firstIndex { ($0["ip_version"] as? Int) == 6 && ($0["action"] as? String) == "reject" }
        )
        let sniffIdx = try XCTUnwrap(rules.firstIndex { ($0["action"] as? String) == "sniff" })
        XCTAssertEqual(rejectIPv6Idx, 0)
        XCTAssertLessThan(rejectIPv6Idx, sniffIdx)
        XCTAssertNil(route["find_process"])

        // When IPv6 is explicitly enabled on iOS, IPv6 traffic must not be rejected,
        // and uppercase/padded log levels must normalize to lowercase for sing-box.
        config.settings.dns.enableIPv6 = true
        config.settings.logLevel = "  DEBUG \n"
        let ipv6Rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(isIOS: true)
        )
        let ipv6Root = try XCTUnwrap(
            JSONSerialization.jsonObject(with: Data(ipv6Rendered.json.utf8)) as? [String: Any]
        )
        let ipv6Log = try XCTUnwrap(ipv6Root["log"] as? [String: Any])
        XCTAssertEqual(ipv6Log["level"] as? String, "debug")
        let ipv6Route = try XCTUnwrap(ipv6Root["route"] as? [String: Any])
        let ipv6Rules = try XCTUnwrap(ipv6Route["rules"] as? [[String: Any]])
        XCTAssertFalse(ipv6Rules.contains { ($0["ip_version"] as? Int) == 6 && ($0["action"] as? String) == "reject" })

        let experimental = try XCTUnwrap(root["experimental"] as? [String: Any])
        let clashAPI = try XCTUnwrap(experimental["clash_api"] as? [String: Any])
        XCTAssertNil(clashAPI["external_controller"])
        let cacheFile = try XCTUnwrap(experimental["cache_file"] as? [String: Any])
        XCTAssertEqual(cacheFile["path"] as? String, "/private/caches/cache.db")
    }

    func testIOSRejectsProcessNameRulesAndPreservesRuleOrder() throws {
        var config = AppConfig()
        config.nodes = [
            TsubasaNode(name: "SG", server: "198.51.100.20:15300", derivedPSK: samplePSK),
        ]
        config.userRules = [
            UserRule(kind: .processName, pattern: "Safari", outbound: TsubasaXConstants.groupDefault),
        ]

        XCTAssertThrowsError(
            try CoreProfileGenerator.generate(config: config, options: ProfileRenderOptions(isIOS: true))
        ) { error in
            XCTAssertEqual(error as? ProfileGeneratorError, .unsupportedProcessRuleOnIOS)
        }

        config.userRules = [
            UserRule(kind: .domainSuffix, pattern: "custom.example", outbound: "SG"),
        ]
        let rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(isIOS: true)
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.json.utf8)) as? [String: Any])
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let rules = try XCTUnwrap(route["rules"] as? [[String: Any]])

        let customIdx = try XCTUnwrap(rules.firstIndex { ($0["domain_suffix"] as? [String]) == ["custom.example"] })
        let privateIdx = try XCTUnwrap(rules.firstIndex {
            $0["clash_mode"] == nil && ($0["ip_is_private"] as? Bool) == true
        })
        XCTAssertLessThan(customIdx, privateIdx)
    }

    func testAutoAndTCPNodesExpandToAnyTLSAndFallbackGroup() throws {
        let pinHex = String(repeating: "01", count: 32)
        let expectedPinB64 = Data(repeating: 0x01, count: 32).base64EncodedString()

        let autoNode = TsubasaNode(
            name: "Edge-Auto",
            server: "198.51.100.10:443",
            derivedPSK: samplePSK,
            transport: "auto",
            obfs: true,
            obfsPrefix: "tls",
            sni: "edge.example.com",
            pin: pinHex
        )
        let tcpNode = TsubasaNode(
            name: "Edge-TCP",
            server: "198.51.100.11:443",
            derivedPSK: "",
            transport: "tcp",
            obfs: false,
            sni: "tcp.example.com",
            pin: pinHex
        )
        let legacyAutoNoPW = TsubasaNode(
            name: "Edge-Legacy",
            server: "198.51.100.12:15300",
            derivedPSK: samplePSK,
            transport: "auto"
        )

        var config = AppConfig()
        config.nodes = [autoNode, tcpNode, legacyAutoNoPW]

        let rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(
                isIOS: true,
                nodeSecrets: [
                    autoNode.id: NodeSecretCredentials(password: "auto-secret"),
                    tcpNode.id: NodeSecretCredentials(password: "tcp-secret"),
                ]
            )
        )
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.json.utf8)) as? [String: Any])
        let outbounds = try XCTUnwrap(root["outbounds"] as? [[String: Any]])
        var byTag: [String: [String: Any]] = [:]
        for item in outbounds {
            if let tag = item["tag"] as? String {
                byTag[tag] = item
            }
        }

        let primary = try XCTUnwrap(byTag["Edge-Auto::tsubasa"])
        XCTAssertEqual(primary["type"] as? String, "tsubasa")
        XCTAssertEqual(primary["transport"] as? String, "udp")
        XCTAssertNil(primary["tls_pin"])

        let anytls = try XCTUnwrap(byTag["Edge-Auto::anytls"])
        XCTAssertEqual(anytls["type"] as? String, "anytls")
        XCTAssertEqual(anytls["server"] as? String, "198.51.100.10")
        XCTAssertEqual(anytls["server_port"] as? Int, 443)
        XCTAssertEqual(anytls["password"] as? String, "auto-secret")
        XCTAssertEqual(anytls["min_idle_session"] as? Int, 0)
        let tls = try XCTUnwrap(anytls["tls"] as? [String: Any])
        XCTAssertEqual(tls["enabled"] as? Bool, true)
        XCTAssertEqual(tls["server_name"] as? String, "edge.example.com")
        XCTAssertEqual(tls["certificate_public_key_sha256"] as? [String], [expectedPinB64])

        let fbGroup = try XCTUnwrap(byTag["Edge-Auto"])
        XCTAssertEqual(fbGroup["type"] as? String, "fallback")
        XCTAssertEqual(fbGroup["outbounds"] as? [String], ["Edge-Auto::tsubasa", "Edge-Auto::anytls"])

        let directAnyTLS = try XCTUnwrap(byTag["Edge-TCP"])
        XCTAssertEqual(directAnyTLS["type"] as? String, "anytls")
        XCTAssertEqual(directAnyTLS["password"] as? String, "tcp-secret")

        let legacy = try XCTUnwrap(byTag["Edge-Legacy"])
        XCTAssertEqual(legacy["type"] as? String, "tsubasa")
        XCTAssertEqual(legacy["transport"] as? String, "udp")
        XCTAssertNil(byTag["Edge-Legacy::anytls"])

        // Desktop (macOS) sets min_idle_session to 1.
        let macRendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(
                isIOS: false,
                nodeSecrets: [
                    autoNode.id: NodeSecretCredentials(password: "auto-secret"),
                    tcpNode.id: NodeSecretCredentials(password: "tcp-secret"),
                ]
            )
        )
        let macRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(macRendered.json.utf8)) as? [String: Any])
        let macOutbounds = try XCTUnwrap(macRoot["outbounds"] as? [[String: Any]])
        let macTCP = try XCTUnwrap(macOutbounds.first { ($0["tag"] as? String) == "Edge-TCP" })
        XCTAssertEqual(macTCP["min_idle_session"] as? Int, 1)
    }

    func testAutoNodeRejectsConflictingInternalSuffixTags() {
        let autoNode = TsubasaNode(
            name: "Edge",
            server: "198.51.100.10:443",
            derivedPSK: samplePSK,
            transport: "auto"
        )
        let collidingPrimary = TsubasaNode(
            name: "Edge::tsubasa",
            server: "198.51.100.11:443",
            derivedPSK: samplePSK,
            transport: "udp"
        )
        let collidingFallback = TsubasaNode(
            name: "Edge::anytls",
            server: "198.51.100.12:443",
            derivedPSK: samplePSK,
            transport: "udp"
        )

        var configPrimaryFirst = AppConfig()
        configPrimaryFirst.nodes = [collidingPrimary, autoNode]
        XCTAssertThrowsError(
            try CoreProfileGenerator.generate(
                config: configPrimaryFirst,
                options: ProfileRenderOptions(
                    isIOS: true,
                    nodeSecrets: [autoNode.id: NodeSecretCredentials(password: "auto-secret")]
                )
            )
        ) { error in
            XCTAssertEqual(error as? ProfileGeneratorError, .invalidNodeTag("Edge::tsubasa"))
        }

        var configFallbackFirst = AppConfig()
        configFallbackFirst.nodes = [collidingFallback, autoNode]
        XCTAssertThrowsError(
            try CoreProfileGenerator.generate(
                config: configFallbackFirst,
                options: ProfileRenderOptions(
                    isIOS: true,
                    nodeSecrets: [autoNode.id: NodeSecretCredentials(password: "auto-secret")]
                )
            )
        ) { error in
            XCTAssertEqual(error as? ProfileGeneratorError, .invalidNodeTag("Edge::anytls"))
        }

        var configAutoFirst = AppConfig()
        configAutoFirst.nodes = [autoNode, collidingPrimary]
        XCTAssertThrowsError(
            try CoreProfileGenerator.generate(
                config: configAutoFirst,
                options: ProfileRenderOptions(
                    isIOS: true,
                    nodeSecrets: [autoNode.id: NodeSecretCredentials(password: "auto-secret")]
                )
            )
        ) { error in
            XCTAssertEqual(error as? ProfileGeneratorError, .invalidNodeTag("Edge::tsubasa"))
        }
    }
}

final class CoreProfileFakeIPTests: XCTestCase {
    private let samplePSK = String(repeating: "ab", count: 32)

    func testFakeIPTTLAndLocalDomainBypass() throws {
        let rulesetDir = try makeTempRulesetDir(tags: [TsubasaXConstants.rulesetGeositeCN])
        defer { try? FileManager.default.removeItem(at: rulesetDir) }

        var config = AppConfig()
        config.nodes = [TsubasaNode(name: "JP", server: "198.51.100.30:15300", derivedPSK: samplePSK)]
        config.userRules = [
            UserRule(kind: .domainSuffix, pattern: "vpn.internal", outbound: TsubasaXConstants.groupAI),
        ]
        config.settings.dns.bootstrapServer = "223.5.5.5"
        config.settings.dns.directProtocol = .doh
        config.settings.dns.enableIPv6 = true

        let root = try renderRoot(config: config, rulesetDirectory: rulesetDir.path)
        let dns = try XCTUnwrap(root["dns"] as? [String: Any])
        let servers = try XCTUnwrap(dns["servers"] as? [[String: Any]])
        XCTAssertTrue(servers.contains {
            ($0["tag"] as? String) == TsubasaXConstants.dnsLocal && ($0["type"] as? String) == "local"
        })

        let dnsRules = try XCTUnwrap(dns["rules"] as? [[String: Any]])
        let fakeIPRules = dnsRules.filter { ($0["server"] as? String) == TsubasaXConstants.dnsFakeIP }
        XCTAssertEqual(fakeIPRules.count, 3)
        for rule in fakeIPRules {
            XCTAssertEqual(rule["rewrite_ttl"] as? Int, TsubasaXConstants.defaultFakeIPTTL)
            XCTAssertEqual(rule["query_type"] as? [String], ["A", "AAAA"])
        }

        try assertLocalDNSRuleOrder(dnsRules: dnsRules, localTag: TsubasaXConstants.dnsLocal, hasDirectLocal: true)
        let route = try XCTUnwrap(root["route"] as? [String: Any])
        let routeRules = try XCTUnwrap(route["rules"] as? [[String: Any]])
        try assertLocalRouteRuleOrder(routeRules: routeRules, localTag: TsubasaXConstants.dnsLocal)
    }

    func testLocalDNSServerSelectionAndDisableFakeIP() throws {
        var config = AppConfig()
        config.nodes = [TsubasaNode(name: "JP", server: "198.51.100.30:15300", derivedPSK: samplePSK)]

        // Empty bootstrap reuses dns-bootstrap without creating a duplicate dns-local transport.
        let defaultRoot = try renderRoot(config: config)
        let defaultDNS = try XCTUnwrap(defaultRoot["dns"] as? [String: Any])
        let defaultServers = try XCTUnwrap(defaultDNS["servers"] as? [[String: Any]])
        XCTAssertFalse(defaultServers.contains { ($0["tag"] as? String) == TsubasaXConstants.dnsLocal })
        let defaultRules = try XCTUnwrap(defaultDNS["rules"] as? [[String: Any]])
        XCTAssertTrue(defaultRules.contains {
            $0["clash_mode"] == nil
                && ($0["server"] as? String) == TsubasaXConstants.dnsBootstrap
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })

        // Explicit bootstrap + directProtocol == .local reuses dns-direct and omits duplicate Direct-mode rule.
        config.settings.dns.bootstrapServer = "223.5.5.5"
        config.settings.dns.directProtocol = .local
        config.settings.dns.disableFakeIP = true
        let localDirectRoot = try renderRoot(config: config)
        let localDirectDNS = try XCTUnwrap(localDirectRoot["dns"] as? [String: Any])
        let localDirectServers = try XCTUnwrap(localDirectDNS["servers"] as? [[String: Any]])
        XCTAssertFalse(localDirectServers.contains { ($0["tag"] as? String) == TsubasaXConstants.dnsLocal })
        let localDirectRules = try XCTUnwrap(localDirectDNS["rules"] as? [[String: Any]])
        XCTAssertFalse(localDirectRules.contains { ($0["server"] as? String) == TsubasaXConstants.dnsFakeIP })
        XCTAssertFalse(localDirectRules.contains {
            ($0["clash_mode"] as? String) == "Direct"
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })
        XCTAssertTrue(localDirectRules.contains {
            $0["clash_mode"] == nil
                && ($0["server"] as? String) == TsubasaXConstants.dnsDirect
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })
    }

    private func renderRoot(config: AppConfig, rulesetDirectory: String? = nil) throws -> [String: Any] {
        let rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(isIOS: true, rulesetDirectory: rulesetDirectory)
        )
        return try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.json.utf8)) as? [String: Any])
    }

    private func makeTempRulesetDir(tags: [String]) throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        for tag in tags {
            try Data("SRS".utf8).write(to: dir.appendingPathComponent("\(tag).srs"))
        }
        return dir
    }

    private func assertLocalDNSRuleOrder(
        dnsRules: [[String: Any]],
        localTag: String,
        hasDirectLocal: Bool
    ) throws {
        let directAllIdx = try XCTUnwrap(dnsRules.firstIndex {
            ($0["clash_mode"] as? String) == "Direct"
                && $0["domain_suffix"] == nil
                && ($0["server"] as? String) == TsubasaXConstants.dnsDirect
        })
        if hasDirectLocal {
            let directLocalIdx = try XCTUnwrap(dnsRules.firstIndex {
                ($0["clash_mode"] as? String) == "Direct"
                    && ($0["server"] as? String) == localTag
                    && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
            })
            XCTAssertLessThan(directLocalIdx, directAllIdx)
        }
        let globalLocalIdx = try XCTUnwrap(dnsRules.firstIndex {
            ($0["clash_mode"] as? String) == "Global"
                && ($0["server"] as? String) == localTag
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })
        let globalProxyIdx = try XCTUnwrap(dnsRules.firstIndex {
            ($0["clash_mode"] as? String) == "Global" && $0["domain_suffix"] == nil
        })
        XCTAssertLessThan(globalLocalIdx, globalProxyIdx)

        let userIdx = try XCTUnwrap(dnsRules.firstIndex { ($0["domain_suffix"] as? [String]) == ["vpn.internal"] })
        let localIdx = try XCTUnwrap(dnsRules.firstIndex {
            $0["clash_mode"] == nil
                && ($0["server"] as? String) == localTag
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })
        let cnIdx = try XCTUnwrap(dnsRules.firstIndex {
            ($0["rule_set"] as? [String]) == [TsubasaXConstants.rulesetGeositeCN]
        })
        let fallbackIdx = try XCTUnwrap(dnsRules.firstIndex {
            $0["clash_mode"] == nil && $0["domain_suffix"] == nil && ($0["server"] as? String) == TsubasaXConstants
                .dnsFakeIP
        })
        XCTAssertLessThan(userIdx, localIdx)
        XCTAssertLessThan(localIdx, cnIdx)
        XCTAssertLessThan(cnIdx, fallbackIdx)
    }

    private func assertLocalRouteRuleOrder(routeRules: [[String: Any]], localTag: String) throws {
        let directResolveIdx = try XCTUnwrap(routeRules.firstIndex {
            ($0["clash_mode"] as? String) == "Direct"
                && ($0["action"] as? String) == "resolve"
                && ($0["server"] as? String) == localTag
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })
        let directAllIdx = try XCTUnwrap(routeRules.firstIndex {
            ($0["clash_mode"] as? String) == "Direct" && ($0["outbound"] as? String) == TsubasaXConstants.outboundDirect
        })
        XCTAssertLessThan(directResolveIdx, directAllIdx)

        let globalPrivIdx = try XCTUnwrap(routeRules.firstIndex {
            ($0["clash_mode"] as? String) == "Global" && ($0["ip_is_private"] as? Bool) == true
        })
        let globalResolveIdx = try XCTUnwrap(routeRules.firstIndex {
            ($0["clash_mode"] as? String) == "Global"
                && ($0["action"] as? String) == "resolve"
                && ($0["server"] as? String) == localTag
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })
        let globalDefaultIdx = try XCTUnwrap(routeRules.firstIndex {
            ($0["clash_mode"] as? String) == "Global" && ($0["outbound"] as? String) == TsubasaXConstants.groupDefault
        })
        XCTAssertLessThan(globalPrivIdx, globalDefaultIdx)
        XCTAssertLessThan(globalResolveIdx, globalDefaultIdx)

        let userIdx = try XCTUnwrap(routeRules.firstIndex {
            $0["clash_mode"] == nil && ($0["domain_suffix"] as? [String]) == ["vpn.internal"]
        })
        let ruleResolveIdx = try XCTUnwrap(routeRules.firstIndex {
            $0["clash_mode"] == nil
                && ($0["action"] as? String) == "resolve"
                && ($0["server"] as? String) == localTag
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })
        let ruleLocalDirectIdx = try XCTUnwrap(routeRules.firstIndex {
            $0["clash_mode"] == nil
                && ($0["outbound"] as? String) == TsubasaXConstants.outboundDirect
                && ($0["domain_suffix"] as? [String]) == TsubasaXConstants.localDomainSuffixes
        })
        XCTAssertLessThan(userIdx, ruleResolveIdx)
        XCTAssertLessThan(ruleResolveIdx, ruleLocalDirectIdx)
    }
}
