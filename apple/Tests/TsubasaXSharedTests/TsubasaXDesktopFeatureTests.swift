import Foundation
import XCTest
@testable import TsubasaXDesktopCore
@testable import TsubasaXShared

final class TsubasaXDesktopFeatureTests: XCTestCase {
    func testDNSInputValidatorAcceptsHostsAndIPsAndRejectsSchemesOrPaths() throws {
        XCTAssertEqual(try DesktopDNSInputValidator.normalizeServerHost(" 1.1.1.1 "), "1.1.1.1")
        XCTAssertEqual(try DesktopDNSInputValidator.normalizeServerHost("dns.adguard-dns.com"), "dns.adguard-dns.com")
        XCTAssertEqual(try DesktopDNSInputValidator.normalizeBootstrapIP(""), "")
        XCTAssertEqual(try DesktopDNSInputValidator.normalizeBootstrapIP("223.5.5.5"), "223.5.5.5")
        XCTAssertEqual(try DesktopDNSInputValidator.normalizeBootstrapIP("2400:3200::1"), "2400:3200::1")

        XCTAssertThrowsError(try DesktopDNSInputValidator.normalizeServerHost("   "))
        XCTAssertThrowsError(try DesktopDNSInputValidator.normalizeServerHost("https://1.1.1.1/dns-query"))
        XCTAssertThrowsError(try DesktopDNSInputValidator.normalizeServerHost("1.1.1.1/dns-query"))
        XCTAssertThrowsError(try DesktopDNSInputValidator.normalizeBootstrapIP("dns.alidns.com"))
    }

    func testSubscriptionRefreshSchedulerComputesDueAndBackoffDates() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        let manualSub = SubscriptionSource(name: "Manual", url: "https://a.example/s", cadence: .manual)
        let disabledSub = SubscriptionSource(
            name: "Disabled",
            url: "https://b.example/s",
            cadence: .daily,
            enabled: false
        )
        let neverUpdated = SubscriptionSource(name: "Never", url: "https://c.example/s", cadence: .daily)
        let expired = SubscriptionSource(
            name: "Expired",
            url: "https://d.example/s",
            cadence: .every6Hours,
            lastUpdatedAt: base.addingTimeInterval(-7 * 3600)
        )
        let fresh = SubscriptionSource(
            name: "Fresh",
            url: "https://e.example/s",
            cadence: .daily,
            lastUpdatedAt: base.addingTimeInterval(-2 * 3600)
        )

        let all = [manualSub, disabledSub, neverUpdated, expired, fresh]
        let due = SubscriptionRefreshScheduler.dueSubscriptionIDs(in: all, now: base)
        XCTAssertEqual(Set(due), Set([neverUpdated.id, expired.id]))

        // Recent failure attempt enforces backoff instead of hammering the endpoint.
        let backedOff = SubscriptionRefreshScheduler.dueSubscriptionIDs(
            in: [expired],
            now: base,
            lastAttemptByID: [expired.id: base.addingTimeInterval(-60)],
            retryBackoffSeconds: 900
        )
        XCTAssertTrue(backedOff.isEmpty)

        let nextDue = SubscriptionRefreshScheduler.nextDueDate(
            in: [manualSub, disabledSub, fresh],
            now: base
        )
        XCTAssertEqual(nextDue, fresh.lastUpdatedAt?.addingTimeInterval(24 * 3600))
        XCTAssertNil(SubscriptionRefreshScheduler.nextDueDate(in: [manualSub, disabledSub], now: base))
    }

    func testServiceProbeClassificationCoversAIStreamingAndReachability() {
        let trace = DesktopServiceProbe.parseCloudflareTrace("fl=12f\nip=203.0.113.5\nloc=jp\n")
        XCTAssertEqual(trace.exitIP, "203.0.113.5")
        XCTAssertEqual(trace.region, "JP")

        let gptOK = DesktopServiceProbe.classifyResponse(
            kind: .cloudflareTraceAI,
            statusCode: 200,
            finalURL: "https://chatgpt.com/cdn-cgi/trace",
            bodySnippet: "ip=198.51.100.2\nloc=US\n",
            latencyMS: 88
        )
        XCTAssertEqual(gptOK.status, .available(latencyMS: 88))
        XCTAssertEqual(gptOK.region, "US")
        XCTAssertEqual(gptOK.exitIP, "198.51.100.2")

        let gptHK = DesktopServiceProbe.classifyResponse(
            kind: .cloudflareTraceAI,
            statusCode: 200,
            finalURL: "https://chatgpt.com/cdn-cgi/trace",
            bodySnippet: "ip=198.51.100.3\nloc=HK\n",
            latencyMS: 45
        )
        XCTAssertEqual(gptHK.status, .regionUnsupported)
        XCTAssertEqual(gptHK.region, "HK")

        let nfOriginals = DesktopServiceProbe.classifyResponse(
            kind: .netflixTitle,
            statusCode: 404,
            finalURL: "https://www.netflix.com/title/81280792",
            bodySnippet: "",
            latencyMS: 120
        )
        XCTAssertEqual(nfOriginals.status, .originalsOnly(latencyMS: 120))

        let geminiBlocked = DesktopServiceProbe.classifyResponse(
            kind: .geminiWeb,
            statusCode: 200,
            finalURL: "https://gemini.google.com/unsupported",
            bodySnippet: "",
            latencyMS: 75
        )
        XCTAssertEqual(geminiBlocked.status, .regionUnsupported)
    }

    func testServiceProbeBackfillPrefersAITraceForGeminiAndSkipsBilibili() {
        let probeResults = [
            ServiceProbeResult(
                id: "chatgpt",
                name: "ChatGPT",
                badge: "AI",
                pinnedOnOverview: true,
                status: .available(latencyMS: 60),
                region: "US",
                exitIP: "198.51.100.10"
            ),
            ServiceProbeResult(
                id: "gemini",
                name: "Gemini",
                badge: "GM",
                pinnedOnOverview: false,
                status: .available(latencyMS: 70)
            ),
            ServiceProbeResult(
                id: "google",
                name: "Google",
                badge: "G",
                pinnedOnOverview: true,
                status: .available(latencyMS: 40)
            ),
            ServiceProbeResult(
                id: "bilibili",
                name: "Bilibili",
                badge: "BL",
                pinnedOnOverview: false,
                status: .available(latencyMS: 20)
            ),
        ]
        let backfilled = DesktopServiceProbe.backfillExitMetadata(
            results: probeResults,
            fallbackIP: "203.0.113.9",
            fallbackRegion: "JP"
        )
        XCTAssertEqual(backfilled.first { $0.id == "gemini" }?.region, "US")
        XCTAssertEqual(backfilled.first { $0.id == "google" }?.region, "JP")
        XCTAssertNil(backfilled.first { $0.id == "bilibili" }?.region)
    }

    func testQRCodeCodecRoundTripAndErrorHandling() throws {
        XCTAssertThrowsError(try QRCodeCodec.makeImage(payload: "")) { error in
            XCTAssertEqual(error as? QRCodeCodecError, .emptyPayload)
        }
        XCTAssertThrowsError(try QRCodeCodec.decodePayloads(imageData: Data())) { error in
            XCTAssertEqual(error as? QRCodeCodecError, .unreadableImage)
        }

        #if os(macOS)
        let uri = "tsubasa://secret-pass@example.com:443?transport=udp&obfs=1&sni=cdn.example.com#Tokyo-01"
        let cgImage = try QRCodeCodec.makeImage(payload: uri, moduleScale: 8)
        let png = try QRCodeCodec.pngData(of: cgImage)
        XCTAssertFalse(png.isEmpty)
        let decoded = try QRCodeCodec.decodePayloads(imageData: png)
        XCTAssertEqual(decoded, [uri])
        #endif
    }
}

final class TsubasaXDesktopSSOTContractTests: XCTestCase {
    func testRuleTryAndDNSDecisionsDecodeCoreSSOTContract() throws {
        let tryJSON = """
        {
          "domain": "openai.com",
          "ip": "",
          "port": 443,
          "network": "tcp",
          "mode": "Rule",
          "matched": true,
          "rule_index": 11,
          "rule": "rule_set=geosite-ai",
          "action": "route",
          "outbound": "AI 专线",
          "resolved_outbound": "JP-01",
          "chain": ["AI 专线", "默认出口", "JP-01"],
          "dns_server": "dns-fakeip",
          "dns_rule": "query_type=[A]",
          "dns_action": "route"
        }
        """
        let tryResult = try JSONDecoder().decode(RuleTryResult.self, from: Data(tryJSON.utf8))
        XCTAssertTrue(tryResult.matched)
        XCTAssertEqual(tryResult.ruleIndex, 11)
        XCTAssertEqual(tryResult.resolvedOutbound, "JP-01")
        XCTAssertEqual(tryResult.dnsServer, "dns-fakeip")

        let decisionsJSON = """
        {
          "capacity": 256,
          "count": 1,
          "low_memory": false,
          "decisions": [
            {
              "id": 42,
              "timestamp": "2026-12-26T05:30:00Z",
              "domain": "api.openai.com",
              "query_type": "A",
              "server": "dns-fakeip",
              "server_type": "fakeip",
              "rcode": "NOERROR",
              "answers": ["198.18.0.12"],
              "is_fakeip": true,
              "latency_ms": 0,
              "matched_rule": "rule_set=geosite-ai",
              "action": "route",
              "outbound": "AI 专线",
              "resolved_outbound": "JP-01"
            }
          ]
        }
        """
        let snapshot = try AtomicFileStore.makeDefaultDecoder().decode(
            DNSDecisionsSnapshot.self,
            from: Data(decisionsJSON.utf8)
        )
        XCTAssertEqual(snapshot.capacity, 256)
        XCTAssertEqual(snapshot.decisions.count, 1)
        XCTAssertEqual(snapshot.decisions.first?.isFakeIP, true)
        XCTAssertEqual(snapshot.decisions.first?.answers, ["198.18.0.12"])
    }

    func testCloseByRuleAndRulesetSyncDecodeCoreSSOTContract() throws {
        let closeReq = ConnectionRuleMatcher.from(kind: .domainSuffix, pattern: "example.com")
        let closeData = try JSONEncoder().encode(closeReq)
        let closeObj = try XCTUnwrap(JSONSerialization.jsonObject(with: closeData) as? [String: Any])
        XCTAssertEqual(closeObj["kind"] as? String, "DOMAIN-SUFFIX")
        XCTAssertEqual(closeObj["pattern"] as? String, "example.com")

        let closeResp = try JSONDecoder().decode(
            CloseConnectionsByRuleResponse.self,
            from: Data(#"{"closed":2,"closed_ids":["id-1","id-2"]}"#.utf8)
        )
        XCTAssertEqual(closeResp.closed, 2)
        XCTAssertEqual(closeResp.closedIDs, ["id-1", "id-2"])

        let syncJSON = """
        {
          "rulesets": [
            {
              "tag": "custom-ads",
              "path": "/tmp/custom-ads.srs",
              "url": "https://example.com/ads.srs",
              "origin": "remote",
              "size": 4096,
              "updated_at": "2026-12-26T05:30:00Z"
            }
          ],
          "errors": {
            "custom-broken": "http 404"
          }
        }
        """
        let syncResp = try JSONDecoder().decode(DesktopRulesetSyncResponse.self, from: Data(syncJSON.utf8))
        XCTAssertEqual(syncResp.rulesets.count, 1)
        XCTAssertEqual(syncResp.rulesets.first?.tag, "custom-ads")
        XCTAssertEqual(syncResp.errors["custom-broken"], "http 404")

        let converted = CoreRulesetRecord(
            record: RulesetRecord(
                tag: "custom-ads",
                path: "/tmp/custom-ads.srs",
                url: "https://example.com/ads.srs",
                origin: "remote",
                sha256: "abc",
                etag: nil,
                size: 4096,
                updatedAt: Date(timeIntervalSince1970: 1_700_000_000),
                lastAttemptAt: nil,
                lastError: nil
            )
        )
        XCTAssertEqual(converted.tag, "custom-ads")
        XCTAssertEqual(converted.size, 4096)
    }
}
