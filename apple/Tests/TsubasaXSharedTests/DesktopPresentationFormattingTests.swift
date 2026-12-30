import Foundation
import XCTest
@testable import TsubasaXDesktopCore

final class DesktopPresentationFormattingTests: XCTestCase {
    func testByteFormatUsesThreeSignificantDigitsAcrossUnits() {
        let kib: UInt64 = 1024
        let mib = kib * 1024
        let gib = mib * 1024
        let tib = gib * 1024
        let cases: [(UInt64, String)] = [
            (0, "0 B"),
            (1023, "1023 B"),
            (1024, "1.00 KB"),
            (10 * kib, "10.0 KB"),
            (100 * kib, "100 KB"),
            (942 * kib, "942 KB"),
            (1024 * kib - 1, "1.00 MB"),
            (4 * mib + 634 * kib, "4.62 MB"),
            (38 * mib + 410 * kib, "38.4 MB"),
            (318 * mib, "318 MB"),
            (2 * gib + 492 * mib, "2.48 GB"),
            (5 * tib, "5.00 TB"),
            (UInt64.max, "16384 PB"),
        ]
        for (input, expected) in cases {
            XCTAssertEqual(DesktopByteFormat.bytes(input), expected, "input \(input)")
        }
    }

    func testRateFormatHandlesCarryAndInvalidValues() {
        let kib = 1024.0
        let mib = kib * 1024.0
        XCTAssertEqual(DesktopByteFormat.rate(12.8 * mib), "12.8 MB/s")
        XCTAssertEqual(DesktopByteFormat.rate(3.2 * mib), "3.2 MB/s")
        XCTAssertEqual(DesktopByteFormat.rate(100 * kib), "100 KB/s")
        XCTAssertEqual(DesktopByteFormat.rate(1023.6), "1.0 KB/s")
        XCTAssertEqual(DesktopByteFormat.rate(1024 * kib - 1), "1.0 MB/s")
        XCTAssertEqual(DesktopByteFormat.rate(512), "512 B/s")
        XCTAssertEqual(DesktopByteFormat.rate(-5), "0 B/s")
        XCTAssertEqual(DesktopByteFormat.rate(.nan), "0 B/s")
        XCTAssertEqual(DesktopByteFormat.rate(.infinity), "0 B/s")
    }

    func testElapsedClockKeepsLeadingZeros() {
        XCTAssertEqual(DesktopElapsedFormat.clock(seconds: 0), "00:00:00")
        XCTAssertEqual(DesktopElapsedFormat.clock(seconds: 6138), "01:42:18")
        XCTAssertEqual(DesktopElapsedFormat.clock(seconds: -1), "00:00:00")
        XCTAssertEqual(DesktopElapsedFormat.compact(seconds: 0), "00:00")
        XCTAssertEqual(DesktopElapsedFormat.compact(seconds: 252), "04:12")
        XCTAssertEqual(DesktopElapsedFormat.compact(seconds: 3600), "1:00:00")
        XCTAssertEqual(DesktopElapsedFormat.compact(seconds: 3725), "1:02:05")
    }

    func testLogPayloadExtractsModuleFromSingBoxTags() {
        let cases: [String: DesktopLogPayload] = [
            "router: match geosite-ai": DesktopLogPayload(module: "router", message: "match geosite-ai"),
            "outbound/tsubasa[Tokyo-01]: handshake done": DesktopLogPayload(
                module: "tsubasa",
                message: "handshake done"
            ),
            "inbound/mixed[mixed-in]: inbound connection": DesktopLogPayload(
                module: "mixed",
                message: "inbound connection"
            ),
            "[12345 4ms] router: match domain": DesktopLogPayload(module: "router", message: "match domain"),
            "system proxy applied: ok": DesktopLogPayload(module: "app", message: "system proxy applied: ok"),
            "no separator here": DesktopLogPayload(module: "app", message: "no separator here"),
            ": empty tag": DesktopLogPayload(module: "app", message: ": empty tag"),
            "[x]: only instance": DesktopLogPayload(module: "app", message: "only instance"),
        ]
        for (raw, expected) in cases {
            XCTAssertEqual(DesktopLogPayload(raw), expected, raw)
        }
    }

    func testRuleMatchClassifiesClashRuleStrings() {
        XCTAssertEqual(DesktopRuleMatch(rule: "final", payload: "").kind, .fallback)
        XCTAssertEqual(DesktopRuleMatch(rule: "Match", payload: "").kind, .fallback)
        XCTAssertEqual(DesktopRuleMatch(rule: "", payload: "").kind, .fallback)
        let ruleSet = DesktopRuleMatch(rule: "rule_set=geosite-ai", payload: "")
        XCTAssertEqual(ruleSet.kind, .ruleSet)
        XCTAssertEqual(ruleSet.value, "geosite-ai")
        let alias = DesktopRuleMatch(rule: "RuleSet", payload: "geoip-cn")
        XCTAssertEqual(alias.kind, .ruleSet)
        XCTAssertEqual(alias.value, "geoip-cn")
        let suffix = DesktopRuleMatch(rule: "domain_suffix", payload: "github.com")
        XCTAssertEqual(suffix.kind, .matcher("domain_suffix"))
        XCTAssertEqual(suffix.value, "github.com")
    }

    func testClashTimestampAcceptsNanosecondFractions() throws {
        let date = try XCTUnwrap(ClashTimestamp.parse("2026-12-24T16:21:02.114567891+08:00"))
        let reference = try XCTUnwrap(ClashTimestamp.parse("2026-12-24T08:21:02.114Z"))
        XCTAssertEqual(date.timeIntervalSince1970, reference.timeIntervalSince1970, accuracy: 0.001)
        XCTAssertNotNil(ClashTimestamp.parse("2026-12-24T08:21:02Z"))
        XCTAssertNil(ClashTimestamp.parse(""))
        XCTAssertNil(ClashTimestamp.parse("not-a-date"))
    }

    func testServerAddressStripsPortOnlyWhenUnambiguous() {
        XCTAssertEqual(DesktopServerAddress.host(of: "jp1.example.com:443"), "jp1.example.com")
        XCTAssertEqual(DesktopServerAddress.host(of: "203.0.113.10:8443"), "203.0.113.10")
        XCTAssertEqual(DesktopServerAddress.host(of: "[2001:db8::1]:443"), "2001:db8::1")
        XCTAssertEqual(DesktopServerAddress.host(of: "2001:db8::1"), "2001:db8::1")
        XCTAssertEqual(DesktopServerAddress.host(of: "example.com"), "example.com")
        XCTAssertEqual(DesktopServerAddress.host(of: "example.com:abc"), "example.com:abc")
        XCTAssertEqual(DesktopServerAddress.host(of: ":443"), ":443")
        XCTAssertEqual(DesktopServerAddress.host(of: "[]"), "[]")
    }
}
