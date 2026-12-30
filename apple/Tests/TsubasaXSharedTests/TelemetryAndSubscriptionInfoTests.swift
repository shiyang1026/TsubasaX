import Foundation
import Testing
@testable import TsubasaXShared

struct TsubasaTelemetryDecodingTests {
    private static let legacyOutboundJSON = """
    {"tag":"node-a","channel_mode":"datagram","transport":"udp","active_transport":"udp","quiesced":false,
     "active_connections":3,"open_streams":1,"streams_available":true,"datagrams_available":true,
     "rtt_ms":42.5,"min_rtt_ms":30,"btlbw_mbps":12.5,"loss_rate":0.02,"fec_enabled":true,"harq_enabled":true,
     "fec_delivered":1000,"fec_recovered":25,"fec_repair_rate":0.025,"max_wire":1350,"bytes_up":10,
     "bytes_down":20,"secured":true,"active_server":"1.2.3.4:443","quiesce_count":0,"fallback_count":0}
    """

    private static let relayOutboundJSON = """
    {"tag":"node-b","channel_mode":"datagram","transport":"auto","active_transport":"udp","quiesced":false,
     "active_connections":1,"open_streams":0,"streams_available":true,"datagrams_available":true,
     "rtt_ms":80,"min_rtt_ms":70,"btlbw_mbps":0.4,"loss_rate":0,"fec_enabled":false,"harq_enabled":false,
     "fec_delivered":0,"fec_recovered":0,"fec_repair_rate":0,"max_wire":1400,"window_lo":1200,"window_hi":1280,
     "bytes_up":0,"bytes_down":0,"secured":true,"active_server":"relay:443","quiesce_count":1,"fallback_count":2,
     "fallback_active":true,"http3_downgrade_count":7,
     "paths":[
       {"id":2,"active":false,"dead":true,"rtt_ms":0,"known":false,"in_known":false,"pressed":false,
        "sent":5,"received":0},
       {"id":0,"active":true,"dead":false,"rtt_ms":60,"loss_rate":0.1,"known":true,"loss_in_rate":0.05,
        "in_known":true,"pressed":true,"sent":100,"received":90},
       {"id":1,"active":false,"dead":false,"rtt_ms":75,"known":false,"in_known":false,"pressed":false,
        "sent":3,"received":3}
     ],
     "hops":[
       {"hop":1,"min_rtt_ms":40,"loss_rate":0.01,"btlbw_mbps":50,"window_lo":0,"window_hi":0},
       {"hop":0,"min_rtt_ms":20,"loss_rate":0,"btlbw_mbps":80,"window_lo":1100,"window_hi":1150}
     ]}
    """

    private func decode(_ json: String) throws -> TsubasaOutboundTelemetry {
        try JSONDecoder().decode(TsubasaOutboundTelemetry.self, from: Data(json.utf8))
    }

    @Test func legacyPayloadWithoutWindowAndHopsDecodesWithDefaults() throws {
        let telemetry = try decode(Self.legacyOutboundJSON)
        #expect(telemetry.windowLo == 0)
        #expect(telemetry.windowHi == 0)
        #expect(telemetry.lossInRate == nil)
        #expect(telemetry.fallbackActive == false)
        #expect(telemetry.http3DowngradeCount == 0)
        #expect(telemetry.lookCutSites == nil)
        #expect(telemetry.hops == nil)
        let details = TsubasaLinkDetails(telemetry: telemetry)
        #expect(details.sizeWindow == nil)
        #expect(details.hops.isEmpty)
        #expect(details.lookCutSites.isEmpty)
        #expect(details.hasLookCutSites == false)
        #expect(details.fecRecoveryRate == 0.025)
        #expect(details.fallbackState == .native)
    }

    @Test func relayPayloadExposesSortedPathsHopsAndWindows() throws {
        let telemetry = try decode(Self.relayOutboundJSON)
        let details = TsubasaLinkDetails(telemetry: telemetry)
        #expect(details.paths.map(\.id) == [0, 1, 2])
        #expect(details.paths.map(\.state) == [.active, .standby, .dead])
        #expect(details.activePathCount == 1)
        #expect(details.paths[0].knownOutboundLoss == 0.1)
        #expect(details.paths[0].knownInboundLoss == 0.05)
        #expect(details.paths[1].knownOutboundLoss == nil)
        #expect(details.hops.map(\.hop) == [0, 1])
        #expect(details.hops[0].sizeWindow == 1100...1150)
        #expect(details.hops[1].sizeWindow == nil)
        #expect(details.sizeWindow == 1200...1280)
        #expect(details.maxWire == 1400)
        #expect(details.fecRecoveryRate == nil)
        #expect(details.fallbackState == .anyTLSFallback)
        #expect(details.fallbackCount == 2)
        #expect(details.http3DowngradeCount == 7)
    }

    @Test func roundTripPreservesNewFields() throws {
        let original = try decode(Self.relayOutboundJSON)
        let encoded = try JSONEncoder().encode(original)
        let decoded = try JSONDecoder().decode(TsubasaOutboundTelemetry.self, from: encoded)
        #expect(decoded == original)
    }

    @Test func lossInRateDecodesAndRoundTrips() throws {
        let withLossInJSON = Self.legacyOutboundJSON.replacingOccurrences(
            of: "\"loss_rate\":0.02,",
            with: "\"loss_rate\":0.129,\"loss_in_rate\":0.129,"
        )
        let telemetry = try decode(withLossInJSON)
        #expect(telemetry.lossRate == 0.129)
        #expect(telemetry.lossInRate == 0.129)
        let encoded = try JSONEncoder().encode(telemetry)
        let roundTripped = try JSONDecoder().decode(TsubasaOutboundTelemetry.self, from: encoded)
        #expect(roundTripped == telemetry)
    }

    @Test func lookCutSitesDecodesNormalizesAndOmitsWhenNil() throws {
        let withCutSitesJSON = Self.legacyOutboundJSON.replacingOccurrences(
            of: "\"fallback_count\":0}",
            with: "\"fallback_count\":0,\"look_cut_sites\":[\"a.example\",\" b.example \",\"\",\"a.example\"]}"
        )
        let telemetry = try decode(withCutSitesJSON)
        #expect(telemetry.lookCutSites == ["a.example", " b.example ", "", "a.example"])
        let details = TsubasaLinkDetails(telemetry: telemetry)
        #expect(details.hasLookCutSites)
        #expect(details.lookCutSites == ["a.example", "b.example"])

        let encodedWithSites = try JSONEncoder().encode(telemetry)
        let roundTripped = try JSONDecoder().decode(TsubasaOutboundTelemetry.self, from: encodedWithSites)
        #expect(roundTripped == telemetry)

        let emptySitesJSON = Self.legacyOutboundJSON.replacingOccurrences(
            of: "\"fallback_count\":0}",
            with: "\"fallback_count\":0,\"look_cut_sites\":[]}"
        )
        let emptyDetails = try TsubasaLinkDetails(telemetry: decode(emptySitesJSON))
        #expect(emptyDetails.hasLookCutSites == false)
        #expect(emptyDetails.lookCutSites.isEmpty)

        let legacyEncoded = try JSONEncoder().encode(decode(Self.legacyOutboundJSON))
        let legacyDict = try #require(JSONSerialization.jsonObject(with: legacyEncoded) as? [String: Any])
        #expect(legacyDict["look_cut_sites"] == nil)
    }

    @Test(arguments: [
        (0, 0, false),
        (1200, 1100, false),
        (0, 1280, true),
        (1300, 1300, true),
    ])
    func sizeWindowFollowsTsubasaActiveRule(lo: Int, hi: Int, active: Bool) {
        #expect((TsubasaOutboundTelemetry.activeSizeWindow(lo: lo, hi: hi) != nil) == active)
    }

    @Test(arguments: [
        ("auto", "anytls", "anytls", TsubasaFallbackState.anyTLSFallback),
        ("tcp", "anytls", "anytls", TsubasaFallbackState.anyTLSOnly),
        ("udp", "udp", "datagram", TsubasaFallbackState.native),
        ("auto", "udp", "stream", TsubasaFallbackState.native),
    ])
    func fallbackStateResolution(
        transport: String,
        activeTransport: String,
        channelMode: String,
        expected: TsubasaFallbackState
    ) throws {
        let json = Self.legacyOutboundJSON
            .replacingOccurrences(of: "\"transport\":\"udp\"", with: "\"transport\":\"\(transport)\"")
            .replacingOccurrences(
                of: "\"active_transport\":\"udp\"",
                with: "\"active_transport\":\"\(activeTransport)\""
            )
            .replacingOccurrences(of: "\"channel_mode\":\"datagram\"", with: "\"channel_mode\":\"\(channelMode)\"")
        let details = try TsubasaLinkDetails(telemetry: decode(json))
        #expect(details.fallbackState == expected)
    }

    @Test(arguments: [
        (0.0, "—"),
        (-3.0, "—"),
        (4.25, "4.2 ms"),
        (42.6, "43 ms"),
    ])
    func rttFormatting(milliseconds: Double, expected: String) {
        #expect(TsubasaTelemetryFormatter.rtt(milliseconds) == expected)
    }

    @Test(arguments: [
        (nil, "—"),
        (0.4, "400 Kbps"),
        (12.34, "12.3 Mbps"),
        (250.0, "250 Mbps"),
    ] as [(Double?, String)])
    func bandwidthFormatting(mbps: Double?, expected: String) {
        #expect(TsubasaTelemetryFormatter.bandwidth(mbps) == expected)
    }
}

struct SubscriptionUserInfoTests {
    @Test func standardHeaderParses() throws {
        let info = try #require(
            SubscriptionUserInfo.parse("upload=455727941; download=6174315083; total=1073741824000; expire=1671815872")
        )
        #expect(info.upload == 455_727_941)
        #expect(info.download == 6_174_315_083)
        #expect(info.total == 1_073_741_824_000)
        #expect(info.expire == Date(timeIntervalSince1970: 1_671_815_872))
        #expect(info.usedBytes == 6_630_043_024)
        #expect(info.remainingBytes == 1_073_741_824_000 - 6_630_043_024)
    }

    @Test(arguments: [
        ("UPLOAD = 1 ;Download=2;  TOTAL=10", SubscriptionUserInfo(upload: 1, download: 2, total: 10)),
        ("upload=1.5e3; download=2.9; total=1E4", SubscriptionUserInfo(upload: 1500, download: 2, total: 10000)),
        ("upload=1; expire=0", SubscriptionUserInfo(upload: 1)),
        ("upload=-5; download=7; total=abc", SubscriptionUserInfo(download: 7)),
        ("total=1e30", SubscriptionUserInfo(total: UInt64.max)),
        ("download=3;;foo=bar;=9;expire", SubscriptionUserInfo(download: 3)),
    ])
    func tolerantParsing(header: String, expected: SubscriptionUserInfo) {
        #expect(SubscriptionUserInfo.parse(header) == expected)
    }

    @Test(arguments: ["", "foo=1; bar=2", "upload=; download=nan", "  ;  ; "])
    func headersWithoutKnownNumericKeysReturnNil(header: String) {
        #expect(SubscriptionUserInfo.parse(header) == nil)
    }

    @Test func quotaPresentationBoundaries() {
        let unlimited = SubscriptionUserInfo(upload: 5, download: 5)
        #expect(unlimited.hasQuota == false)
        #expect(unlimited.usageFraction == nil)
        #expect(unlimited.remainingBytes == nil)

        let exceeded = SubscriptionUserInfo(upload: 80, download: 40, total: 100)
        #expect(exceeded.usageFraction == 1)
        #expect(exceeded.remainingBytes == 0)

        let saturated = SubscriptionUserInfo(upload: UInt64.max, download: 1, total: 10)
        #expect(saturated.usedBytes == UInt64.max)
    }

    @Test func expiryEvaluation() throws {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = try #require(TimeZone(identifier: "UTC"))
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let info = SubscriptionUserInfo(expire: now.addingTimeInterval(3 * 86400))
        #expect(info.isExpired(at: now) == false)
        #expect(info.daysUntilExpiry(from: now, calendar: calendar) == 3)
        #expect(info.isExpired(at: now.addingTimeInterval(4 * 86400)))
        #expect(SubscriptionUserInfo(total: 1).daysUntilExpiry(from: now) == nil)
    }

    @Test func legacySubscriptionSourceDecodesWithoutUserInfo() throws {
        let legacy = """
        {"id":"7C4A1B4E-7E3E-4C55-9E9C-2E4D2C9B6F10","name":"Main","url":"https://example.com/sub",
         "cadence":"daily","nodeCount":3,"enabled":true}
        """
        let decoded = try JSONDecoder().decode(SubscriptionSource.self, from: Data(legacy.utf8))
        #expect(decoded.userInfo == nil)
        #expect(decoded.nodeCount == 3)
    }
}
