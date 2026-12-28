import Foundation
import XCTest
@testable import TsubasaXCoreBridge
@testable import TsubasaXShared

final class ProtocolAndIPContractTests: XCTestCase {
    private let samplePSK = String(repeating: "ab", count: 32)

    func testLegacyNodeDecodesEmptyIPAndNewIPFlowsThroughSSOTAndBackup() throws {
        let legacyNodeJSON = """
        {"id":"11111111-1111-1111-1111-111111111111","name":"Old","server":"198.51.100.1:443",
        "derivedPSK":"\(samplePSK)","transport":"udp","obfs":false}
        """
        let legacyNode = try JSONDecoder().decode(TsubasaNode.self, from: Data(legacyNodeJSON.utf8))
        XCTAssertEqual(legacyNode.ip, "")

        let ipNode = TsubasaNode(
            name: "Assigned",
            server: "198.51.100.8:15300",
            derivedPSK: samplePSK,
            transport: "udp",
            obfs: true,
            obfsPrefix: "",
            ip: "10.9.0.5/24,fd09::5/64",
            protocolOptions: TsubasaProtocolOptions(noTailRepair: true, autotune: "30m")
        )
        var config = AppConfig(nodes: [ipNode])
        config.settings.protocolDefaults = TsubasaProtocolOptions(noTailRepair: false, autotune: "15m")

        let req = CoreSSOTProfileRequest.from(config: config, options: ProfileRenderOptions(isIOS: true))
        let reqData = try JSONEncoder().encode(req)
        let reqRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: reqData) as? [String: Any])

        let nodes = try XCTUnwrap(reqRoot["nodes"] as? [[String: Any]])
        XCTAssertEqual(nodes.first?["ip"] as? String, "10.9.0.5/24,fd09::5/64")
        let nodeOpts = try XCTUnwrap(nodes.first?["protocol"] as? [String: Any])
        XCTAssertEqual(nodeOpts["no_tail_repair"] as? Bool, true)
        XCTAssertEqual(nodeOpts["autotune"] as? String, "30m")

        let defaults = try XCTUnwrap(reqRoot["protocol_defaults"] as? [String: Any])
        XCTAssertEqual(defaults["no_tail_repair"] as? Bool, false)
        XCTAssertEqual(defaults["autotune"] as? String, "15m")

        let rendered = try CoreProfileGenerator.generate(config: config, options: ProfileRenderOptions(isIOS: true))
        let renderedRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(rendered.json.utf8)) as? [String: Any])
        let outbounds = try XCTUnwrap(renderedRoot["outbounds"] as? [[String: Any]])
        let tsubasaOutbound = try XCTUnwrap(outbounds.first(where: { ($0["type"] as? String) == "tsubasa" }))
        XCTAssertEqual(tsubasaOutbound["ip"] as? String, "10.9.0.5/24,fd09::5/64")

        let backup = ConfigBackupMapper.buildBackup(
            from: config,
            nodeSecrets: [:],
            platform: "macos",
            appVersion: "1.0"
        )
        XCTAssertEqual(backup.manualNodes.first?.ip, "10.9.0.5/24,fd09::5/64")
        let applied = ConfigBackupMapper.applyBackup(backup, to: AppConfig(), mode: .replace)
        XCTAssertEqual(applied.config.nodes.first?.ip, "10.9.0.5/24,fd09::5/64")
        XCTAssertEqual(applied.config.nodes.first?.protocolOptions?.noTailRepair, true)
        XCTAssertEqual(applied.config.nodes.first?.protocolOptions?.autotune, "30m")
    }

    func testValidateNodeFallbackNormalizesAndRejectsInvalidIP() throws {
        let valid = ParsedTsubasaURI(
            name: "V",
            server: "198.51.100.1:443",
            password: "pw",
            ip: " 10.9.0.5/24 "
        )
        let validated = try CoreSSOTBridge.validateNode(valid, runtime: UnavailableCoreRuntime())
        XCTAssertEqual(validated.ip, "10.9.0.5/24")

        let invalid = ParsedTsubasaURI(
            name: "Bad",
            server: "198.51.100.1:443",
            password: "pw",
            ip: "not-a-cidr"
        )
        XCTAssertThrowsError(try CoreSSOTBridge.validateNode(invalid, runtime: UnavailableCoreRuntime()))

        let quicAutoSite = try CoreSSOTBridge.validateNode(
            ParsedTsubasaURI(
                name: "QUICAutoSite",
                server: "198.51.100.1:443",
                password: "pw",
                transport: "udp",
                sni: "   ",
                look: "quic",
                hello: "browser"
            ),
            runtime: UnavailableCoreRuntime()
        )
        XCTAssertEqual(quicAutoSite.look, "quic")
        XCTAssertEqual(quicAutoSite.sni, "")
        XCTAssertEqual(quicAutoSite.hello, "browser")

        let tlsAutoSite = try CoreSSOTBridge.validateNode(
            ParsedTsubasaURI(
                name: "TLSAutoSite",
                server: "198.51.100.1:443",
                password: "pw",
                transport: "faketcp",
                sni: "",
                look: "tls"
            ),
            runtime: UnavailableCoreRuntime()
        )
        XCTAssertEqual(tlsAutoSite.look, "tls")
        XCTAssertEqual(tlsAutoSite.sni, "")
    }
}
