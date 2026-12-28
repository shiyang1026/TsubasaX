import Foundation
import XCTest
@testable import TsubasaXShared

final class IPv4RouteAndStorageTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("tsubasax-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock {
            try? FileManager.default.removeItem(at: dir)
        }
        return dir
    }

    func testCIDRSubtractionCarvesOutTunSubnetCleanly() throws {
        let base = try XCTUnwrap(IPv4CIDR.parse("172.16.0.0/12"))
        let tun = try XCTUnwrap(IPv4CIDR.parse("172.19.0.1/30"))
        let pieces = IPv4RoutePlanner.subtract(base: base, removing: tun)

        XCTAssertEqual(pieces.count, 18)
        let totalHosts: UInt64 = pieces.reduce(0) { $0 + (UInt64(1) << UInt64(32 - $1.prefixLength)) }
        let expected: UInt64 = (UInt64(1) << 20) - 4
        XCTAssertEqual(totalHosts, expected)

        for piece in pieces {
            let mask: UInt32 = ~UInt32(0) << UInt32(32 - piece.prefixLength)
            XCTAssertNotEqual(tun.network & mask, piece.network, "Excluded route must never overlap TUN subnet")
        }
    }

    func testConfigStoreRollsBackToLastGoodOnCorruption() throws {
        let dir = try makeTempDir()
        let store = AppConfigStore(
            configURL: dir.appendingPathComponent("config.json"),
            lastGoodURL: dir.appendingPathComponent("config.last-good.json")
        )

        var cfg = AppConfig()
        cfg.settings.outboundMode = .global
        try store.save(cfg)
        try store.markLastGood(cfg)

        try Data("corrupted-json{{{".utf8).write(to: dir.appendingPathComponent("config.json"))
        let recovered = store.load()
        XCTAssertTrue(recovered.recoveredFromBackup)
        XCTAssertEqual(recovered.config.settings.outboundMode, .global)
        XCTAssertNotNil(recovered.warningMessage)
    }

    func testConfigStoreMigratesLegacyV1GVisorDefaultToSystemAndPreservesV2Override() throws {
        let dir = try makeTempDir()
        let store = AppConfigStore(
            configURL: dir.appendingPathComponent("config.json"),
            lastGoodURL: dir.appendingPathComponent("config.last-good.json")
        )

        var legacy = AppConfig(schemaVersion: 1)
        legacy.settings.mobileNetwork.tunStack = .gvisor
        legacy.settings.mobileNetwork.includeAllNetworks = false
        try store.save(legacy)

        let migrated = store.load()
        XCTAssertEqual(migrated.config.schemaVersion, AppConfig.currentSchemaVersion)
        XCTAssertEqual(migrated.config.settings.mobileNetwork.tunStack, .system)

        // Explicit user switch back to gVisor on schemaVersion 2 must remain sticky.
        var explicit = migrated.config
        explicit.settings.mobileNetwork.tunStack = .gvisor
        try store.save(explicit)

        let reloaded = store.load()
        XCTAssertEqual(reloaded.config.settings.mobileNetwork.tunStack, .gvisor)

        // Legacy v1 config with includeAllNetworks enabled must stay on gVisor after migration.
        var allNetLegacy = AppConfig(schemaVersion: 1)
        allNetLegacy.settings.mobileNetwork.tunStack = .gvisor
        allNetLegacy.settings.mobileNetwork.includeAllNetworks = true
        try store.save(allNetLegacy)
        let allNetMigrated = store.load()
        XCTAssertEqual(allNetMigrated.config.schemaVersion, AppConfig.currentSchemaVersion)
        XCTAssertEqual(allNetMigrated.config.settings.mobileNetwork.tunStack, .gvisor)

        // Corrupted primary recovering from v1 backup must also migrate default gVisor to system.
        var backupLegacy = AppConfig(schemaVersion: 1)
        backupLegacy.settings.mobileNetwork.tunStack = .gvisor
        backupLegacy.settings.mobileNetwork.includeAllNetworks = false
        backupLegacy.settings.logLevel = "info"
        try store.markLastGood(backupLegacy)
        try Data("broken{".utf8).write(to: dir.appendingPathComponent("config.json"))
        let recoveredMigrated = store.load()
        XCTAssertTrue(recoveredMigrated.recoveredFromBackup)
        XCTAssertEqual(recoveredMigrated.config.schemaVersion, AppConfig.currentSchemaVersion)
        XCTAssertEqual(recoveredMigrated.config.settings.mobileNetwork.tunStack, .system)
        XCTAssertEqual(recoveredMigrated.config.settings.logLevel, "warn")

        // Schema v2 default logLevel "info" must migrate to "warn", while explicit "debug" stays intact.
        var v2Info = AppConfig(schemaVersion: 2)
        v2Info.settings.logLevel = "info"
        try store.save(v2Info)
        let v2Migrated = store.load()
        XCTAssertEqual(v2Migrated.config.schemaVersion, AppConfig.currentSchemaVersion)
        XCTAssertEqual(v2Migrated.config.settings.logLevel, "warn")

        var v2Debug = AppConfig(schemaVersion: 2)
        v2Debug.settings.logLevel = "debug"
        try store.save(v2Debug)
        XCTAssertEqual(store.load().config.settings.logLevel, "debug")

        // Explicit user switch back to "info" on schemaVersion 3 must remain sticky.
        var v3Info = v2Migrated.config
        v3Info.settings.logLevel = "info"
        try store.save(v3Info)
        XCTAssertEqual(store.load().config.settings.logLevel, "info")
    }

    func testRulesetStoreEnforcesBudgetAndRollback() throws {
        let dir = try makeTempDir()
        let store = RulesetStore(directory: dir, maxBudgetBytes: 64)

        let v1 = Data("srs-v1-payload".utf8)
        _ = try store.stageAndReplace(
            tag: "geosite-cn",
            url: "https://example.com/a.srs",
            data: v1,
            etag: "e1"
        ) { _ in }
        let v2 = Data("srs-v2-payload".utf8)
        _ = try store.stageAndReplace(
            tag: "geosite-cn",
            url: "https://example.com/a.srs",
            data: v2,
            etag: "e2"
        ) { _ in }
        XCTAssertEqual(try Data(contentsOf: store.fileURL(for: "geosite-cn")), v2)
        XCTAssertTrue(store.hasBackup(for: "geosite-cn"))
        XCTAssertTrue(store.rollbackToPrevious(tag: "geosite-cn"))
        XCTAssertFalse(store.hasBackup(for: "geosite-cn"))
        XCTAssertEqual(try Data(contentsOf: store.fileURL(for: "geosite-cn")), v1)
        let rolled = try XCTUnwrap(store.loadRecords().first(where: { $0.tag == "geosite-cn" }))
        XCTAssertEqual(rolled.origin, "rollback")
        XCTAssertEqual(rolled.size, Int64(v1.count))
        XCTAssertNil(rolled.etag)

        store.recordFailure(tag: "geosite-cn", url: "https://example.com/a.srs", errorMessage: "timeout")
        XCTAssertEqual(store.loadRecords().first?.lastError, "timeout")
        store.markChecked(tag: "geosite-cn")
        XCTAssertNil(store.loadRecords().first?.lastError)

        let oversized = Data(repeating: 0x01, count: 128)
        XCTAssertThrowsError(
            try store.stageAndReplace(
                tag: "geosite-cn",
                url: "https://example.com/a.srs",
                data: oversized,
                etag: nil
            ) { _ in }
        )
    }
}

extension IPv4RouteAndStorageTests {
    func testCrashLoopBreakerDetectsAbnormalExitAndTripsCircuit() throws {
        let dir = try makeTempDir()
        let paths = TsubasaXContainerPaths(
            sharedRoot: dir.appendingPathComponent("shared", isDirectory: true),
            privateRoot: dir.appendingPathComponent("private", isDirectory: true),
            privateCacheRoot: dir.appendingPathComponent("cache", isDirectory: true)
        )
        let coordinator = TunnelStateCoordinator(
            paths: paths,
            windowSeconds: 60,
            maxAbnormalExitsInWindow: 3,
            cooldownSeconds: 120
        )

        let t0 = Date(timeIntervalSince1970: 1_700_000_000)
        let d1 = coordinator.evaluateAndMarkExtensionStart(pid: 100, now: t0)
        XCTAssertFalse(d1.detectedPreviousCrash)
        XCTAssertFalse(d1.circuitTripped)

        // Simulate 3 consecutive abnormal kills without clean stopTunnel.
        let d2 = coordinator.evaluateAndMarkExtensionStart(pid: 101, now: t0.addingTimeInterval(5))
        XCTAssertTrue(d2.detectedPreviousCrash)
        XCTAssertFalse(d2.circuitTripped)

        let d3 = coordinator.evaluateAndMarkExtensionStart(pid: 102, now: t0.addingTimeInterval(10))
        XCTAssertTrue(d3.detectedPreviousCrash)
        XCTAssertFalse(d3.circuitTripped)

        let d4 = coordinator.evaluateAndMarkExtensionStart(pid: 103, now: t0.addingTimeInterval(15))
        XCTAssertTrue(d4.detectedPreviousCrash)
        XCTAssertTrue(d4.circuitTripped)

        // Tripped cooldown retry must not double-count the already consumed abnormal exit.
        let d4Retry = coordinator.evaluateAndMarkExtensionStart(pid: 1031, now: t0.addingTimeInterval(20))
        XCTAssertFalse(d4Retry.detectedPreviousCrash)
        XCTAssertTrue(d4Retry.circuitTripped)
        XCTAssertEqual(d4Retry.recentCrashCount, 3)

        // Clean stop resets abnormal signal when user clears circuit.
        coordinator.resetCrashHistory()
        let d5 = coordinator.evaluateAndMarkExtensionStart(pid: 104, now: t0.addingTimeInterval(25))
        XCTAssertFalse(d5.circuitTripped)
        coordinator.markExtensionCleanStop(stopReason: 1, lastFootprintBytes: 22_000_000, pid: 104)
        let d6 = coordinator.evaluateAndMarkExtensionStart(pid: 105, now: t0.addingTimeInterval(30))
        XCTAssertFalse(d6.detectedPreviousCrash)

        // Repeated startup failures also trip the On-Demand crash-loop breaker.
        coordinator.resetCrashHistory()
        coordinator.recordStartupFailure(reason: "bad profile", lastFootprintBytes: 10_000_000, pid: 201, now: t0)
        coordinator.recordStartupFailure(
            reason: "bad profile",
            lastFootprintBytes: 10_000_000,
            pid: 202,
            now: t0.addingTimeInterval(5)
        )
        coordinator.recordStartupFailure(
            reason: "bad profile",
            lastFootprintBytes: 10_000_000,
            pid: 203,
            now: t0.addingTimeInterval(10)
        )
        let dStartFail = coordinator.evaluateAndMarkExtensionStart(pid: 204, now: t0.addingTimeInterval(12))
        XCTAssertTrue(dStartFail.circuitTripped)
    }

    func testDisableOrphanedRulesPreservesCustomGroupTargets() {
        var cfg = AppConfig()
        cfg.nodes = [TsubasaNode(name: "N1", server: "198.51.100.1:15300")]
        cfg.customGroups = [CustomGroupConfig(tag: "Media", outbounds: ["N1"])]
        cfg.userRules = [
            UserRule(kind: .domainSuffix, pattern: "media.example", outbound: "Media"),
            UserRule(kind: .domainSuffix, pattern: "gone.example", outbound: "DeletedNode"),
        ]
        let disabled = cfg.disableOrphanedUserRules()
        XCTAssertEqual(disabled, 1)
        XCTAssertTrue(cfg.userRules[0].enabled)
        XCTAssertFalse(cfg.userRules[1].enabled)
    }

    func testDeduplicateNodeNamesAvoidsSuffixCollisions() {
        var cfg = AppConfig()
        cfg.customGroups = [CustomGroupConfig(tag: "Media", outbounds: ["HK"])]
        cfg.nodes = [
            TsubasaNode(name: "HK", server: "198.51.100.1:15300"),
            TsubasaNode(name: "HK", server: "198.51.100.2:15300"),
            TsubasaNode(name: "HK (2)", server: "198.51.100.3:15300"),
            TsubasaNode(name: "Media", server: "198.51.100.4:15300"),
        ]
        cfg.deduplicateNodeNames()
        let names = cfg.nodes.map(\.name)
        XCTAssertEqual(Set(names).count, 4)
        XCTAssertEqual(names.prefix(3), ["HK", "HK (2)", "HK (2) (2)"])
        XCTAssertNotEqual(names[3], "Media")
    }

    func testDiagnosticBundleRedactsSecretsAndRespectsLimit() throws {
        let dir = try makeTempDir()
        let logStore = TsubasaXRollingLogStore(directory: dir.appendingPathComponent("logs", isDirectory: true))
        let logEntry = TsubasaXLogEntry(
            level: "info",
            component: "test",
            event: "sub_fetch",
            message: "fetched https://panel.example.com/sub/top-secret-token and tsubasa://my-secret@1.2.3.4:443"
        )
        logStore.append(logEntry)

        var cfg = AppConfig()
        cfg.subscriptions = [
            SubscriptionSource(name: "Main", url: "https://panel.example.com/sub/live-sub-token"),
        ]
        cfg.nodes = [
            TsubasaNode(name: "N1", server: "198.51.100.1:15300", derivedPSK: String(repeating: "ff", count: 32)),
        ]

        let extTail = "{\"psk\":\"deadbeef\",\"msg\":\"tsubasa://rawpass@2.2.2.2:443\"}\n"
            + "Authorization: Bearer super-jwt-token password=\"a b\" (secret=xyz99)"
        let input = DiagnosticBundleInput(
            config: cfg,
            environment: DiagnosticEnvironmentInfo(appVersion: "0.1.0", osVersion: "iOS 26.0", coreVersion: "dev"),
            statusSnapshot: TunnelSharedStatusSnapshot(state: .connected, processFootprintBytes: 24_000_000),
            crashHistory: CrashHistoryRecord(),
            appLogStore: logStore,
            extensionLogTail: extTail
        )
        let bundleURL = try DiagnosticBundleBuilder.buildRedactedBundle(
            input: input,
            outputDirectory: dir.appendingPathComponent("diag", isDirectory: true),
            maxBytes: 16384
        )

        let data = try Data(contentsOf: bundleURL)
        XCTAssertLessThanOrEqual(data.count, 16384)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        XCTAssertFalse(text.contains("top-secret-token"))
        XCTAssertFalse(text.contains("live-sub-token"))
        XCTAssertFalse(text.contains("my-secret"))
        XCTAssertFalse(text.contains("rawpass"))
        XCTAssertFalse(text.contains("deadbeef"))
        XCTAssertFalse(text.contains("super-jwt-token"))
        XCTAssertFalse(text.contains("xyz99"))
        XCTAssertFalse(text.contains("a b"))
        XCTAssertFalse(text.contains(String(repeating: "ff", count: 32)))
        XCTAssertTrue(text.contains(TsubasaXLogging.redactedPlaceholder))
    }

    func testExtensionCacheDBResetAndStorageFootprint() throws {
        let dir = try makeTempDir()
        let paths = TsubasaXContainerPaths(
            sharedRoot: dir.appendingPathComponent("shared", isDirectory: true),
            privateRoot: dir.appendingPathComponent("private", isDirectory: true),
            privateCacheRoot: dir.appendingPathComponent("cache", isDirectory: true)
        )
        try FileManager.default.createDirectory(at: paths.extensionWorkingDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: paths.sharedRulesetsDirectory, withIntermediateDirectories: true)

        try Data(repeating: 0x11, count: 64).write(to: paths.extensionWorkingCacheDBURL)
        try Data(repeating: 0x22, count: 300).write(
            to: paths.sharedRulesetsDirectory.appendingPathComponent("geosite-cn.srs")
        )

        let smallReset = ExtensionCacheMaintenance.resetOversizedCacheDBIfNeeded(paths: paths, maxBytes: 128)
        XCTAssertFalse(smallReset.didReset)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.extensionWorkingCacheDBURL.path))

        let walURL = URL(fileURLWithPath: paths.extensionWorkingCacheDBURL.path + "-wal")
        let shmURL = URL(fileURLWithPath: paths.extensionWorkingCacheDBURL.path + "-shm")
        try Data(repeating: 0x33, count: 100).write(to: walURL)
        try Data(repeating: 0x44, count: 32).write(to: shmURL)

        let before = ExtensionCacheMaintenance.storageFootprint(paths: paths)
        XCTAssertEqual(before.cacheDBBytes, 196)
        XCTAssertEqual(before.rulesetsBytes, 300)
        XCTAssertEqual(before.logContext()["cache_db_bytes"], "196")
        XCTAssertEqual(before.logContext()["rulesets_bytes"], "300")

        let oversizedReset = ExtensionCacheMaintenance.resetOversizedCacheDBIfNeeded(paths: paths, maxBytes: 128)
        XCTAssertTrue(oversizedReset.didReset)
        XCTAssertEqual(oversizedReset.previousBytes, 196)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.extensionWorkingCacheDBURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: walURL.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: shmURL.path))
        XCTAssertEqual(ExtensionCacheMaintenance.storageFootprint(paths: paths).cacheDBBytes, 0)
    }

    func testIOSDefaultConfigDisablesDHTWithoutOverwritingExplicitUserConfig() throws {
        XCTAssertEqual(TsubasaXConstants.extensionMemorySafetyMarginMiB, 8)
        XCTAssertEqual(TsubasaXConstants.extensionMemoryWarningBytes, 32 * 1024 * 1024)
        XCTAssertEqual(TsubasaXConstants.extensionMemoryCriticalBytes, 36 * 1024 * 1024)
        XCTAssertEqual(TsubasaXConstants.maxExtensionCacheDBBytes, 8 * 1024 * 1024)

        XCTAssertFalse(AppConfig.defaultConfig(isIOS: true).settings.mesh.enableDHT)
        XCTAssertTrue(AppConfig.defaultConfig(isIOS: false).settings.mesh.enableDHT)

        let dir = try makeTempDir()
        let store = AppConfigStore(
            configURL: dir.appendingPathComponent("config.json"),
            lastGoodURL: dir.appendingPathComponent("config.last-good.json"),
            defaultConfig: { AppConfig.defaultConfig(isIOS: true) }
        )
        XCTAssertFalse(store.load().config.settings.mesh.enableDHT)

        var explicit = AppConfig.defaultConfig(isIOS: true)
        explicit.settings.mesh.enableDHT = true
        try store.save(explicit)
        XCTAssertTrue(store.load().config.settings.mesh.enableDHT)
    }

    func testNodePSKDerivationPlannerBackfillsMissingViaPSKWithoutRederivingExistingPSK() throws {
        let existingPSK = String(repeating: "aa", count: 32)
        let nodeWithVia = TsubasaNode(
            name: "Relay-A",
            server: "198.51.100.1:443",
            derivedPSK: existingPSK,
            derivedViaPSK: "",
            transport: "udp"
        )
        let nodeBothMissing = TsubasaNode(
            name: "Relay-B",
            server: "198.51.100.2:443",
            derivedPSK: "",
            derivedViaPSK: "",
            transport: "auto"
        )
        let tcpNode = TsubasaNode(
            name: "TCP-Only",
            server: "198.51.100.3:443",
            derivedPSK: "",
            derivedViaPSK: "",
            transport: "tcp"
        )
        var nodes = [nodeWithVia, nodeBothMissing, tcpNode]
        let passwords: [UUID: String] = [
            nodeWithVia.id: "pw-a",
            nodeBothMissing.id: "pw-b",
        ]
        let viaPasswords: [UUID: String] = [
            nodeWithVia.id: "shared-via",
            nodeBothMissing.id: "shared-via",
        ]

        let pending = try NodePSKDerivationPlanner.planMissingDerivations(
            nodes: nodes,
            readPassword: { passwords[$0] },
            readViaPassword: { viaPasswords[$0] }
        )
        XCTAssertEqual(pending.count, 2)
        XCTAssertNil(pending[0].passwordToDerive)
        XCTAssertEqual(pending[0].viaPasswordToDerive, "shared-via")
        XCTAssertEqual(pending[1].passwordToDerive, "pw-b")
        XCTAssertEqual(pending[1].viaPasswordToDerive, "shared-via")

        var calls: [String] = []
        let updates = try NodePSKDerivationPlanner.deriveAll(pending: pending) { secret in
            calls.append(secret)
            return "psk:\(secret)"
        }
        // shared-via must be derived once and cached; pw-a must never be re-derived.
        XCTAssertEqual(calls, ["shared-via", "pw-b"])

        NodePSKDerivationPlanner.apply(updates, to: &nodes)
        XCTAssertEqual(nodes[0].derivedPSK, existingPSK)
        XCTAssertEqual(nodes[0].derivedViaPSK, "psk:shared-via")
        XCTAssertEqual(nodes[1].derivedPSK, "psk:pw-b")
        XCTAssertEqual(nodes[1].derivedViaPSK, "psk:shared-via")
        XCTAssertEqual(nodes[2].derivedPSK, "")
    }
}
