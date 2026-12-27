import Foundation
import Testing
@testable import TsubasaXCoreBridge
@testable import TsubasaXShared

struct Phase1ProtocolAndRuleSetContractTests {
    private let samplePSK = String(repeating: "ab", count: 32)

    @Test func protocolOptionsNormalizeAndEncodeExpectedKeys() throws {
        let empty = TsubasaProtocolOptions(paths: 0, hop: "  ", maxRate: "", mtu: -1)
        #expect(empty.isEmpty)
        #expect(empty.normalized() == nil)

        let full = TsubasaProtocolOptions(
            paths: 2,
            hop: " 30s ",
            fec: true,
            fecMinRedundancy: 2,
            fecResidualTarget: 0.01,
            harq: true,
            udpOverStream: false,
            maxRate: "30M",
            connWindow: 4_194_304,
            mtu: 1350,
            http3Downgrade: true,
            rests: false,
            fallbackTimeout: "8s"
        )
        let normalized = try #require(full.normalized())
        #expect(normalized.hop == "30s")

        let data = try JSONEncoder().encode(normalized)
        let raw = try #require(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        #expect(raw["paths"] as? Int == 2)
        #expect(raw["hop"] as? String == "30s")
        #expect(raw["fec"] as? Bool == true)
        #expect(raw["fec_min_redundancy"] as? Int == 2)
        #expect(raw["harq"] as? Bool == true)
        #expect(raw["udp_over_stream"] as? Bool == false)
        #expect(raw["max_rate"] as? String == "30M")
        #expect(raw["conn_window"] as? Int == 4_194_304)
        #expect(raw["mtu"] as? Int == 1350)
        #expect(raw["http3_downgrade"] as? Bool == true)
        #expect(raw["rests"] as? Bool == false)
        #expect(raw["fallback_timeout"] as? String == "8s")
    }

    @Test func legacyAppConfigDecodesWithoutNewPhase1Fields() throws {
        let legacyJSON = """
        {"schemaVersion":3,"nodes":[{"id":"7C4A1B4E-7E3E-4C55-9E9C-2E4D2C9B6F10","name":"JP-1",
         "server":"198.51.100.1:443","derivedPSK":"\(samplePSK)","derivedViaPSK":"","transport":"udp",
         "obfs":false,"obfsPrefix":"","sni":"","pin":"","look":"","enabled":true}],
         "subscriptions":[],"customGroups":[],"userRules":[],"selectedMembers":{},
         "settings":{"theme":"system","language":"zh-cn","outboundMode":"rule","rulesetCadence":"weekly",
         "urlTestURL":"https://www.gstatic.com/generate_204","logLevel":"warn"}}
        """
        let decoded = try JSONDecoder().decode(AppConfig.self, from: Data(legacyJSON.utf8))
        #expect(decoded.nodes.count == 1)
        #expect(decoded.nodes[0].hello.isEmpty)
        #expect(decoded.nodes[0].also.isEmpty)
        #expect(decoded.nodes[0].protocolOptions == nil)
        #expect(decoded.customRuleSets.isEmpty)
        #expect(decoded.settings.protocolDefaults == nil)
    }

    @Test(arguments: [
        ("custom-ads", true),
        ("corp_list.v1", true),
        ("", false),
        (".hidden", false),
        ("a..b", false),
        ("a/b", false),
        ("geosite-cn", false),
        ("geoip-cn", false),
        ("geosite-ai", false),
    ])
    func customRuleSetTagValidation(tag: String, expectedValid: Bool) {
        #expect(CustomRuleSetConfig.isValidTag(tag) == expectedValid)
    }

    @Test func profileAndDelayProbeRequestsForwardProtocolAndCustomRuleSets() {
        var config = AppConfig()
        let node = TsubasaNode(
            name: "JP-1",
            server: "198.51.100.1:443",
            derivedPSK: samplePSK,
            also: ["2001:db8::1", "198.51.100.2:8443"],
            protocolOptions: TsubasaProtocolOptions(paths: 3, maxRate: "50M")
        )
        config.nodes = [node]
        config.settings.protocolDefaults = TsubasaProtocolOptions(http3Downgrade: true, fallbackTimeout: "6s")
        config.customRuleSets = [
            CustomRuleSetConfig(
                tag: "custom-ads",
                url: "https://example.com/ads.srs",
                format: .binary,
                outbound: TsubasaXConstants.outboundBlock,
                reject: true,
                enabled: true
            ),
            CustomRuleSetConfig(
                tag: "orphan-set",
                url: "https://example.com/orphan.json",
                format: .source,
                outbound: "NonExistentGroup",
                reject: false,
                enabled: true
            ),
        ]

        let disabledCount = config.disableOrphanedUserRules()
        #expect(disabledCount == 1)
        #expect(config.customRuleSets[0].enabled)
        #expect(config.customRuleSets[1].enabled == false)

        let req = CoreSSOTProfileRequest.from(config: config, options: ProfileRenderOptions(isIOS: true))
        #expect(req.protocolDefaults?.http3Downgrade == true)
        #expect(req.protocolDefaults?.fallbackTimeout == "6s")
        #expect(req.nodes.first?.also == ["2001:db8::1", "198.51.100.2:8443"])
        #expect(req.nodes.first?.protocolOptions?.paths == 3)
        #expect(req.customRuleSets?.count == 2)
        #expect(req.customRuleSets?.first?.reject == true)
        #expect(req.customRuleSets?.first?.outbound == nil)

        let probe = CoreSSOTDelayProbeRequest.from(
            config: config,
            nodeSecrets: [:],
            options: CoreSSOTDelayProbeOptions(
                targetNodes: ["JP-1"],
                controlAddr: "",
                bearerToken: nil,
                platform: "ios"
            )
        )
        #expect(probe.protocolDefaults?.fallbackTimeout == "6s")
        #expect(probe.nodes.first?.protocolOptions?.maxRate == "50M")
    }

    @Test func rulesetStoreRemoveRecordClearsFilesAndManifestEntry() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsubasax-ruleset-remove-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RulesetStore(directory: dir)
        _ = try store.stageAndReplace(
            tag: "custom-ads",
            url: "https://example.com/ads.srs",
            data: Data("v1".utf8),
            etag: nil,
            validator: { _ in }
        )
        _ = try store.stageAndReplace(
            tag: "custom-ads",
            url: "https://example.com/ads.srs",
            data: Data("v2".utf8),
            etag: nil,
            validator: { _ in }
        )
        #expect(store.loadRecords().map(\.tag) == ["custom-ads"])
        #expect(store.hasBackup(for: "custom-ads"))

        store.removeRecord(tag: "custom-ads")
        #expect(store.loadRecords().isEmpty)
        #expect(store.hasBackup(for: "custom-ads") == false)
        #expect(FileManager.default.fileExists(atPath: store.fileURL(for: "custom-ads").path) == false)
    }
}

struct Phase1IPCAndBackupContractTests {
    private let samplePSK = String(repeating: "cd", count: 32)

    @Test func appMessageRouterDispatchesCloseByRuleTryRuleAndDNSDecisions() throws {
        let service = FakeDiagnosticsService()
        let buffer = TsubasaXLogRingBuffer(capacity: 8)
        let encoder = AtomicFileStore.makeDefaultEncoder()
        let decoder = AtomicFileStore.makeDefaultDecoder()

        let missingPayload = try encoder.encode(AppMessageRequest(action: .closeConnectionsByRule))
        let missingReply = try decoder.decode(
            AppMessageResponse.self,
            from: AppMessageRouter.handle(requestData: missingPayload, service: service, logBuffer: buffer)
        )
        #expect(missingReply.ok == false)

        let closeReq = try encoder.encode(
            AppMessageRequest.closeConnectionsByRule(
                matcherJSON: "{\"kind\":\"DOMAIN\",\"pattern\":\"example.com\"}"
            )
        )
        let closeReply = try decoder.decode(
            AppMessageResponse.self,
            from: AppMessageRouter.handle(requestData: closeReq, service: service, logBuffer: buffer)
        )
        #expect(closeReply.ok)
        let closeData = try #require(closeReply.payloadJSON?.data(using: .utf8))
        let closeResp = try decoder.decode(CloseConnectionsByRuleResponse.self, from: closeData)
        #expect(closeResp.closed == 2)
        #expect(closeResp.closedIDs == ["id-1", "id-2"])

        let tryReq = try encoder.encode(AppMessageRequest.tryRule(domain: "openai.com", port: 443))
        let tryReply = try decoder.decode(
            AppMessageResponse.self,
            from: AppMessageRouter.handle(requestData: tryReq, service: service, logBuffer: buffer)
        )
        #expect(tryReply.ok)
        let tryData = try #require(tryReply.payloadJSON?.data(using: .utf8))
        let tryResult = try decoder.decode(RuleTryResult.self, from: tryData)
        #expect(tryResult.matched)
        #expect(tryResult.resolvedOutbound == "JP-01")
        #expect(tryResult.dnsServer == "dns-fakeip")

        let dnsReq = try encoder.encode(AppMessageRequest.dnsDecisions(limit: 32))
        let dnsReply = try decoder.decode(
            AppMessageResponse.self,
            from: AppMessageRouter.handle(requestData: dnsReq, service: service, logBuffer: buffer)
        )
        #expect(dnsReply.ok)
        let dnsData = try #require(dnsReply.payloadJSON?.data(using: .utf8))
        let dnsSnap = try decoder.decode(DNSDecisionsSnapshot.self, from: dnsData)
        #expect(dnsSnap.capacity == 64)
        #expect(dnsSnap.lowMemory)
        #expect(dnsSnap.decisions.first?.isFakeIP == true)
    }

    @Test func backupMapperHandlesMergeReplaceRedactedAndPSKDerivationSelection() {
        let existingSubNode = TsubasaNode(
            name: "SubNode",
            server: "198.51.100.9:443",
            derivedPSK: samplePSK,
            subscriptionID: UUID()
        )
        let existingManual = TsubasaNode(
            name: "KeepMe",
            server: "198.51.100.10:443",
            derivedPSK: samplePSK,
            sni: "cdn.example.com",
            look: "quic",
            hello: "browser"
        )
        var existing = AppConfig()
        existing.nodes = [existingManual, existingSubNode]
        existing.subscriptions = [SubscriptionSource(name: "Old", url: "https://example.com/sub")]
        existing.settings.protocolDefaults = TsubasaProtocolOptions(paths: 2)

        let built = ConfigBackupMapper.buildBackup(
            from: existing,
            nodeSecrets: [existingManual.id: NodeSecretCredentials(password: "pw-keep")],
            platform: "ios",
            appVersion: "0.1.0"
        )
        #expect(built.manualNodes.map(\.name) == ["KeepMe"])
        #expect(built.manualNodes.first?.password == "pw-keep")
        #expect(built.manualNodes.first?.hello == "browser")
        #expect(built.subscriptions.count == 1)

        let incoming = CoreSSOTConfigBackup(
            sourcePlatform: "windows",
            redacted: false,
            manualNodes: [
                CoreSSOTAppNodeInput(
                    name: "NeedsDerive",
                    server: "198.51.100.20:443",
                    password: "pw-1",
                    transport: "udp"
                ),
                CoreSSOTAppNodeInput(name: "TCPNode", server: "198.51.100.21:443", password: "pw-2", transport: "tcp"),
                CoreSSOTAppNodeInput(name: "RedactedNode", server: "198.51.100.22:443", transport: "udp"),
            ],
            subscriptions: [
                CoreSSOTBackupSubscription(name: "OldDup", url: "https://example.com/sub"),
                CoreSSOTBackupSubscription(name: "NewSub", url: "https://example.com/sub2"),
            ],
            userRules: [
                CoreSSOTBackupUserRule(domainSuffix: ["openai.com", "claude.ai"], outbound: TsubasaXConstants.groupAI),
            ],
            customRuleSets: [
                CoreSSOTCustomRuleSetInput(
                    tag: "custom-ads",
                    url: "https://example.com/ads.srs",
                    format: "binary",
                    reject: true,
                    enabled: true
                ),
            ]
        )

        let merged = ConfigBackupMapper.applyBackup(incoming, to: existing, mode: .merge)
        #expect(merged.removedNodeIDs.isEmpty)
        #expect(merged.config.subscriptions.count == 2)
        #expect(merged.config.userRules.count == 2)
        #expect(merged.config.customRuleSets.count == 1)
        let derivedNames = merged.config.nodes
            .filter { merged.nodeIDsNeedingPSKDerivation.contains($0.id) }
            .map(\.name)
        #expect(derivedNames == ["NeedsDerive"])
        let redactedNode = merged.config.nodes.first { $0.name == "RedactedNode" }
        #expect(redactedNode?.enabled == false)

        let replaced = ConfigBackupMapper.applyBackup(incoming, to: existing, mode: .replace)
        #expect(Set(replaced.removedNodeIDs) == Set([existingManual.id, existingSubNode.id]))
        #expect(replaced.config.nodes.count == 3)
        #expect(replaced.config.settings.protocolDefaults == nil)
    }
}

private final class FakeDiagnosticsService: CoreServiceHandle, @unchecked Sendable {
    func start() throws {}
    func close() throws {}
    func closeIdleConnections() {}
    func handleMemoryPressure(_: CoreMemoryPressureLevel) {}
    func resetNetwork() throws {}
    func statusSnapshotJSON() throws -> Data { Data() }
    func groupsSnapshotJSON() throws -> Data { Data() }
    func connectionsSnapshotJSON(limit _: Int32) throws -> Data { Data() }
    func queryControlRoute(path _: String) throws -> Data { Data() }
    func setOutboundMode(_: String) throws {}
    func selectOutbound(group _: String, outbound _: String) throws {}
    func closeConnection(id _: String) throws {}
    func closeAllConnections() throws {}
    func urlTestOutbound(tag _: String, url _: String, timeoutMS _: Int32) throws -> Int32 { 0 }
    func urlTestGroupJSON(group _: String, url _: String, timeoutMS _: Int32) throws -> Data { Data() }

    func closeConnectionsByRuleJSON(_: String) throws -> Data {
        Data("{\"closed\":2,\"closed_ids\":[\"id-1\",\"id-2\"]}".utf8)
    }

    func tryRuleJSON(domain: String, ip _: String, network: String, process _: String, port: Int32) throws -> Data {
        let json = """
        {"domain":"\(domain)","ip":"","port":\(port),"network":"\(network)","mode":"Rule",
         "matched":true,"rule_index":11,"rule":"rule_set=geosite-ai","action":"route",
         "outbound":"AI 专线","resolved_outbound":"JP-01","chain":["AI 专线","JP-01"],
         "dns_server":"dns-fakeip","dns_rule":"query_type=[A]","dns_action":"route"}
        """
        return Data(json.utf8)
    }

    func dnsDecisionsJSON(limit _: Int32) throws -> Data {
        let json = """
        {"capacity":64,"count":1,"low_memory":true,"decisions":[{"id":42,
         "timestamp":"2026-12-26T05:30:00Z","domain":"api.openai.com","query_type":"A",
         "server":"dns-fakeip","server_type":"fakeip","rcode":"NOERROR","answers":["198.18.0.12"],
         "is_fakeip":true,"latency_ms":0,"matched_rule":"rule_set=geosite-ai","action":"route",
         "outbound":"AI 专线","resolved_outbound":"JP-01"}]}
        """
        return Data(json.utf8)
    }
}
