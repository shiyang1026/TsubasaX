import Foundation
import XCTest
@testable import TsubasaXShared

final class TsubasaURIParserTests: XCTestCase {
    func testParseValidURIsAndRoundTrip() throws {
        let pin = String(repeating: "a1", count: 32)
        let uri = "tsubasa://pass:word@198.51.100.10:15300"
            + "?transport=auto&obfs=tls&sni=edge.example.com&pin=sha256:\(pin)#Tokyo"
        let parsed = try TsubasaURIParser.parseURI(uri)

        XCTAssertEqual(parsed.name, "Tokyo")
        XCTAssertEqual(parsed.server, "198.51.100.10:15300")
        XCTAssertEqual(parsed.password, "pass:word")
        XCTAssertEqual(parsed.transport, "auto")
        XCTAssertTrue(parsed.obfs)
        XCTAssertEqual(parsed.obfsPrefix, "")
        XCTAssertEqual(parsed.sni, "edge.example.com")
        XCTAssertEqual(parsed.pin, pin)

        let formatted = TsubasaURIParser.formatURI(parsed)
        XCTAssertTrue(formatted.contains("obfs=tls"))
        let reparsed = try TsubasaURIParser.parseURI(formatted)
        XCTAssertEqual(reparsed, parsed)

        let explicitTLSPrefix = ParsedTsubasaURI(
            name: "ExplicitTLS",
            server: "198.51.100.10:15300",
            password: "pw",
            transport: "faketcp",
            obfs: true,
            obfsPrefix: "tls"
        )
        XCTAssertTrue(TsubasaURIParser.formatURI(explicitTLSPrefix).contains("obfs=tls"))

        for variant in ["random", "plain", "true", "1"] {
            let obfsRandom = try TsubasaURIParser.parseURI(
                "tsubasa://pw@198.51.100.10:15300?obfs=\(variant)#Rand"
            )
            XCTAssertTrue(obfsRandom.obfs)
            XCTAssertEqual(obfsRandom.obfsPrefix, "none")
            XCTAssertTrue(TsubasaURIParser.formatURI(obfsRandom).contains("obfs=random"))
        }
    }

    func testParseIPv6AndLookModes() throws {
        let quic = try TsubasaURIParser.parseURI(
            "tsubasa://secret@[2001:db8::1]:443?transport=udp&look=quic&sni=www.example.com#日本 东京 01"
        )
        XCTAssertEqual(quic.server, "[2001:db8::1]:443")
        XCTAssertEqual(quic.name, "日本 东京 01")
        XCTAssertEqual(quic.look, "quic")
        XCTAssertFalse(quic.obfs)

        let formattedV6 = TsubasaURIParser.formatURI(quic)
        XCTAssertTrue(formattedV6.contains("[2001:db8::1]:443"))
        XCTAssertEqual(try TsubasaURIParser.parseURI(formattedV6), quic)

        XCTAssertThrowsError(try TsubasaURIParser.normalizeHostPortStrict("2001:db8::1"))

        let tls = try TsubasaURIParser.parseURI(
            "tsubasa://secret@node.example.com:443?transport=faketcp&look=tls&sni=www.example.com&hello=browser"
        )
        XCTAssertEqual(tls.name, "node.example.com:443")
        XCTAssertEqual(tls.transport, "faketcp")
        XCTAssertEqual(tls.look, "tls")
        XCTAssertEqual(tls.hello, "browser")
        let formattedTLS = TsubasaURIParser.formatURI(tls)
        XCTAssertTrue(formattedTLS.contains("look=tls"))
        XCTAssertTrue(formattedTLS.contains("hello=browser"))
        XCTAssertEqual(try TsubasaURIParser.parseURI(formattedTLS), tls)

        let quicBrowser = try TsubasaURIParser.parseURI(
            "tsubasa://secret@node.example.com:443?transport=udp&look=quic&sni=www.example.com&hello=browser#Q"
        )
        XCTAssertEqual(quicBrowser.hello, "browser")
        XCTAssertTrue(TsubasaURIParser.formatURI(quicBrowser).contains("hello=browser"))

        let parsedNoLookHello = try TsubasaURIParser.parseURI(
            "tsubasa://secret@node.example.com:443?transport=udp&hello=browser#Plain"
        )
        XCTAssertEqual(parsedNoLookHello.look, "")
        XCTAssertEqual(parsedNoLookHello.hello, "")

        let helloWithoutLook = ParsedTsubasaURI(
            name: "NoLook",
            server: "node.example.com:443",
            password: "secret",
            look: "",
            hello: "browser"
        )
        XCTAssertFalse(TsubasaURIParser.formatURI(helloWithoutLook).contains("hello=browser"))
    }

    func testParseLookModesWithoutSNIRoundTrip() throws {
        let quicAuto = try TsubasaURIParser.parseURI(
            "tsubasa://secret@198.51.100.10:443?look=quic#AutoQUIC"
        )
        XCTAssertEqual(quicAuto.transport, "udp")
        XCTAssertEqual(quicAuto.look, "quic")
        XCTAssertEqual(quicAuto.sni, "")
        XCTAssertNoThrow(try TsubasaURIParser.validate(quicAuto))
        let formattedQuic = TsubasaURIParser.formatURI(quicAuto)
        XCTAssertTrue(formattedQuic.contains("look=quic"))
        XCTAssertFalse(formattedQuic.contains("sni="))
        XCTAssertEqual(try TsubasaURIParser.parseURI(formattedQuic), quicAuto)

        let quicBrowserAuto = try TsubasaURIParser.parseURI(
            "tsubasa://secret@198.51.100.10:443?transport=auto&look=quic&hello=browser#AutoQUICBrowser"
        )
        XCTAssertEqual(quicBrowserAuto.transport, "auto")
        XCTAssertEqual(quicBrowserAuto.look, "quic")
        XCTAssertEqual(quicBrowserAuto.hello, "browser")
        XCTAssertEqual(quicBrowserAuto.sni, "")
        let formattedQuicBrowser = TsubasaURIParser.formatURI(quicBrowserAuto)
        XCTAssertFalse(formattedQuicBrowser.contains("sni="))
        XCTAssertTrue(formattedQuicBrowser.contains("look=quic"))
        XCTAssertTrue(formattedQuicBrowser.contains("hello=browser"))
        XCTAssertEqual(try TsubasaURIParser.parseURI(formattedQuicBrowser), quicBrowserAuto)

        let tlsAuto = try TsubasaURIParser.parseURI(
            "tsubasa://secret@198.51.100.10:443?transport=faketcp&look=tls#AutoTLS"
        )
        XCTAssertEqual(tlsAuto.transport, "faketcp")
        XCTAssertEqual(tlsAuto.look, "tls")
        XCTAssertEqual(tlsAuto.sni, "")
        XCTAssertNoThrow(try TsubasaURIParser.validate(tlsAuto))
        let formattedTLS = TsubasaURIParser.formatURI(tlsAuto)
        XCTAssertTrue(formattedTLS.contains("look=tls"))
        XCTAssertFalse(formattedTLS.contains("sni="))
        XCTAssertEqual(try TsubasaURIParser.parseURI(formattedTLS), tlsAuto)

        let quicFakeTCPAuto = try TsubasaURIParser.parseURI(
            "tsubasa://secret@198.51.100.10:443?transport=faketcp-auto&look=quic"
        )
        XCTAssertEqual(quicFakeTCPAuto.look, "quic")
        XCTAssertEqual(quicFakeTCPAuto.sni, "")

        let whitespaceSNI = ParsedTsubasaURI(
            name: "TrimSNI",
            server: "198.51.100.10:443",
            password: "secret",
            transport: "udp",
            sni: "   ",
            look: "quic"
        )
        XCTAssertNoThrow(try TsubasaURIParser.validate(whitespaceSNI))
        XCTAssertFalse(TsubasaURIParser.formatURI(whitespaceSNI).contains("sni="))
    }

    func testRejectInvalidURIs() {
        let pin = String(repeating: "a1", count: 32)
        let invalid: [String] = [
            "",
            "http://example.com:443",
            "tsubasa://198.51.100.10:15300",
            "tsubasa://pw@198.51.100.10",
            "tsubasa://pw@198.51.100.10:15300?transport=ws",
            "tsubasa://pw@198.51.100.10:15300?transport=tcp&via=hop-secret",
            "tsubasa://pw@198.51.100.10:443?transport=tcp&look=quic",
            "tsubasa://pw@198.51.100.10:443?transport=udp&look=tls",
            "tsubasa://pw@198.51.100.10:443?look=quic&obfs=tls",
            "tsubasa://pw@198.51.100.10:443?look=quic&sni=a.com&obfs=tls",
            "tsubasa://pw@198.51.100.10:443?look=quic&pin=\(pin)",
            "tsubasa://pw@198.51.100.10:443?transport=tcp&look=tls&sni=a.com",
            "tsubasa://pw@198.51.100.10:443?look=unknown",
            "tsubasa://pw@198.51.100.10:443?pin=deadbeef",
            "tsubasa://pw@198.51.100.10:443?look=quic&sni=a.com&hello=firefox",
            "tsubasa://pw@198.51.100.10:443\ninjected",
        ]
        for raw in invalid {
            XCTAssertThrowsError(try TsubasaURIParser.parseURI(raw), "Expected failure for \(raw)")
        }
    }

    func testParseAndAddressErrorsRedactSecrets() {
        let secret = "super-secret-password-98765"
        XCTAssertThrowsError(
            try TsubasaURIParser.parseURI("tsubasa://\(secret)@bad host:443")
        ) { error in
            XCTAssertFalse(error.localizedDescription.contains(secret))
        }
        XCTAssertThrowsError(
            try TsubasaURIParser.normalizeHostPortStrict("tsubasa://\(secret)@invalid")
        ) { error in
            XCTAssertFalse(error.localizedDescription.contains(secret))
        }
    }

    func testParsePlaintextAndBase64Subscriptions() throws {
        let rawText = """
        # comment line
        tsubasa://pw1@198.51.100.1:15300#Node-A
        ignored-line
        tsubasa://pw2@198.51.100.2:15300?obfs=quic#Node-B
        """
        let plainNodes = try TsubasaURIParser.parseSubscription(Data(rawText.utf8))
        XCTAssertEqual(plainNodes.count, 2)
        XCTAssertEqual(plainNodes[0].name, "Node-A")
        XCTAssertTrue(plainNodes[1].obfs)
        XCTAssertEqual(plainNodes[1].obfsPrefix, "")

        let b64 = Data(rawText.utf8).base64EncodedString()
        let decodedNodes = try TsubasaURIParser.parseSubscription(Data(b64.utf8))
        XCTAssertEqual(decodedNodes, plainNodes)

        let oversized = Data(repeating: 0x41, count: TsubasaURIParser.maxSubscriptionBytes + 1)
        XCTAssertThrowsError(try TsubasaURIParser.parseSubscription(oversized))
    }

    func testParseAndFormatAssignedIP() throws {
        let dualStack = "tsubasa://pass@198.51.100.10:15300?transport=udp&ip=10.9.0.5/24,fd09::5/64#Dual"
        let parsedDual = try TsubasaURIParser.parseURI(dualStack)
        XCTAssertEqual(parsedDual.ip, "10.9.0.5/24,fd09::5/64")
        let formattedDual = TsubasaURIParser.formatURI(parsedDual)
        XCTAssertTrue(formattedDual.contains("ip=10.9.0.5/24,fd09::5/64"))
        XCTAssertEqual(try TsubasaURIParser.parseURI(formattedDual), parsedDual)

        let ipv4Only = try TsubasaURIParser.parseURI("tsubasa://pass@198.51.100.10:15300?ip=10.9.0.5/24#V4")
        XCTAssertEqual(ipv4Only.ip, "10.9.0.5/24")
        XCTAssertEqual(ipv4Only.toNode(derivedPSK: String(repeating: "ab", count: 32)).ip, "10.9.0.5/24")

        let ipv6Only = try TsubasaURIParser.parseURI("tsubasa://pass@198.51.100.10:15300?ip=fd09::5/64#V6")
        XCTAssertEqual(ipv6Only.ip, "fd09::5/64")

        let v6First = try TsubasaURIParser.parseURI("tsubasa://pass@198.51.100.10:15300?ip=fd09::5/64,10.9.0.5/24#V6V4")
        XCTAssertEqual(v6First.ip, "fd09::5/64,10.9.0.5/24")

        for bad in [
            "10.9.0.5",
            "10.9.0.5/24,10.9.0.6/24",
            "fd09::5/64,fd09::6/64",
            "10.9.0.5/33",
            "fd09::5/129",
            "10.9.0.5/24 bad",
            "10.9.0.5/24,",
        ] {
            let encoded = bad.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? bad
            XCTAssertThrowsError(
                try TsubasaURIParser.parseURI("tsubasa://pass@198.51.100.10:15300?ip=\(encoded)#Bad"),
                "expected invalid ip to fail: \(bad)"
            )
        }
    }
}
