import Foundation
import XCTest
@testable import TsubasaXShared

final class CoreProfileAnyTLSFallbackTests: XCTestCase {
    private let samplePSK = String(repeating: "ab", count: 32)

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
    }

    func testMacOSAnyTLSUsesIdleSession() throws {
        let tcpNode = TsubasaNode(
            name: "Edge-TCP",
            server: "198.51.100.11:443",
            derivedPSK: "",
            transport: "tcp",
            obfs: false,
            sni: "tcp.example.com",
            pin: String(repeating: "01", count: 32)
        )
        var config = AppConfig()
        config.nodes = [tcpNode]

        let macRendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(
                isIOS: false,
                nodeSecrets: [tcpNode.id: NodeSecretCredentials(password: "tcp-secret")]
            )
        )
        let macRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(macRendered.json.utf8)) as? [String: Any])
        let macOutbounds = try XCTUnwrap(macRoot["outbounds"] as? [[String: Any]])
        let macTCP = try XCTUnwrap(macOutbounds.first { ($0["tag"] as? String) == "Edge-TCP" })
        XCTAssertEqual(macTCP["min_idle_session"] as? Int, 1)
    }

    func testAutoLookQuicWithoutSNIExpandsCleanly() throws {
        let node = TsubasaNode(
            name: "Auto-QUIC",
            server: "198.51.100.15:443",
            derivedPSK: samplePSK,
            transport: "auto",
            sni: "",
            look: "quic",
            hello: "browser"
        )
        var config = AppConfig()
        config.nodes = [node]

        let rendered = try CoreProfileGenerator.generate(
            config: config,
            options: ProfileRenderOptions(
                isIOS: true,
                nodeSecrets: [node.id: NodeSecretCredentials(password: "auto-pw")]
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

        let primary = try XCTUnwrap(byTag["Auto-QUIC::tsubasa"])
        XCTAssertEqual(primary["look"] as? String, "quic")
        XCTAssertEqual(primary["hello"] as? String, "browser")
        XCTAssertNil(primary["sni"])

        let anytls = try XCTUnwrap(byTag["Auto-QUIC::anytls"])
        XCTAssertEqual(anytls["type"] as? String, "anytls")
        let tls = try XCTUnwrap(anytls["tls"] as? [String: Any])
        XCTAssertEqual(tls["enabled"] as? Bool, true)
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
