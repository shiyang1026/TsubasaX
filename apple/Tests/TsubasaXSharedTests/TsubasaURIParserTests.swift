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
        XCTAssertEqual(parsed.obfsPrefix, "tls")
        XCTAssertEqual(parsed.sni, "edge.example.com")
        XCTAssertEqual(parsed.pin, pin)

        let formatted = TsubasaURIParser.formatURI(parsed)
        let reparsed = try TsubasaURIParser.parseURI(formatted)
        XCTAssertEqual(reparsed, parsed)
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
            "tsubasa://secret@node.example.com:443?transport=faketcp&look=tls&sni=www.example.com"
        )
        XCTAssertEqual(tls.name, "node.example.com:443")
        XCTAssertEqual(tls.transport, "faketcp")
        XCTAssertEqual(tls.look, "tls")
    }

    func testRejectInvalidURIs() {
        let invalid: [String] = [
            "",
            "http://example.com:443",
            "tsubasa://198.51.100.10:15300",
            "tsubasa://pw@198.51.100.10",
            "tsubasa://pw@198.51.100.10:15300?transport=ws",
            "tsubasa://pw@198.51.100.10:15300?transport=tcp&via=hop-secret",
            "tsubasa://pw@198.51.100.10:443?look=quic",
            "tsubasa://pw@198.51.100.10:443?look=quic&sni=a.com&obfs=tls",
            "tsubasa://pw@198.51.100.10:443?transport=tcp&look=tls&sni=a.com",
            "tsubasa://pw@198.51.100.10:443?pin=deadbeef",
            "tsubasa://pw@198.51.100.10:443\ninjected",
        ]
        for raw in invalid {
            XCTAssertThrowsError(try TsubasaURIParser.parseURI(raw), "Expected failure for \(raw)")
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
        XCTAssertEqual(plainNodes[1].obfsPrefix, "tls")

        let b64 = Data(rawText.utf8).base64EncodedString()
        let decodedNodes = try TsubasaURIParser.parseSubscription(Data(b64.utf8))
        XCTAssertEqual(decodedNodes, plainNodes)

        let oversized = Data(repeating: 0x41, count: TsubasaURIParser.maxSubscriptionBytes + 1)
        XCTAssertThrowsError(try TsubasaURIParser.parseSubscription(oversized))
    }
}
