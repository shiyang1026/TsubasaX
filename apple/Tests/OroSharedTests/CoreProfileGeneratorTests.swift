import Foundation
import XCTest
@testable import OroShared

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
        XCTAssertEqual(dns["cache_capacity"] as? Int, OroConstants.defaultIOSDNSCacheCapacity)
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
            UserRule(kind: .processName, pattern: "Safari", outbound: OroConstants.groupDefault),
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
        let privateIdx = try XCTUnwrap(rules.firstIndex { ($0["ip_is_private"] as? Bool) == true })
        XCTAssertLessThan(customIdx, privateIdx)
    }
}
