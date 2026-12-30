import Foundation
import TsubasaXShared
import XCTest

final class RuntimeProfileFingerprintTests: XCTestCase {
    private func makeRuleset(tag: String, sha256: String, size: Int64) throws -> RulesetRecord {
        let json = """
        {"tag":"\(tag)","path":"/tmp/\(tag).srs","url":"https://example.com/\(tag).srs",
         "origin":"bundled","sha256":"\(sha256)","size":\(size),"updated_at":"2026-01-01T00:00:00Z"}
        """
        return try AtomicFileStore.makeDefaultDecoder().decode(RulesetRecord.self, from: Data(json.utf8))
    }

    func testIOSFingerprintIsDeterministicAndSensitiveToInputs() throws {
        var config = AppConfig.defaultConfig(isIOS: true)
        config.nodes = [TsubasaNode(name: "JP-01", server: "198.51.100.1:443")]

        let ruleA = try makeRuleset(tag: "geosite-cn", sha256: "aaa", size: 1024)
        let ruleB = try makeRuleset(tag: "geoip-cn", sha256: "bbb", size: 2048)

        let fp1 = RuntimeProfileFingerprint.iosFingerprint(
            config: config,
            rulesets: [ruleA, ruleB],
            nodeSecretsRevision: 1,
            rulesetDirectory: "/shared/rulesets",
            meshStateDirectory: "/shared/mesh"
        )
        let fpReordered = RuntimeProfileFingerprint.iosFingerprint(
            config: config,
            rulesets: [ruleB, ruleA],
            nodeSecretsRevision: 1,
            rulesetDirectory: "/shared/rulesets",
            meshStateDirectory: "/shared/mesh"
        )
        XCTAssertEqual(fp1, fpReordered)
        XCTAssertEqual(fp1.count, 64)

        let fpSecretBumped = RuntimeProfileFingerprint.iosFingerprint(
            config: config,
            rulesets: [ruleA, ruleB],
            nodeSecretsRevision: 2,
            rulesetDirectory: "/shared/rulesets",
            meshStateDirectory: "/shared/mesh"
        )
        XCTAssertNotEqual(fp1, fpSecretBumped)

        let updatedRuleA = try makeRuleset(tag: "geosite-cn", sha256: "ccc", size: 1024)
        let fpRulesetChanged = RuntimeProfileFingerprint.iosFingerprint(
            config: config,
            rulesets: [updatedRuleA, ruleB],
            nodeSecretsRevision: 1,
            rulesetDirectory: "/shared/rulesets",
            meshStateDirectory: "/shared/mesh"
        )
        XCTAssertNotEqual(fp1, fpRulesetChanged)

        var mutatedConfig = config
        mutatedConfig.settings.outboundMode = .global
        let fpConfigChanged = RuntimeProfileFingerprint.iosFingerprint(
            config: mutatedConfig,
            rulesets: [ruleA, ruleB],
            nodeSecretsRevision: 1,
            rulesetDirectory: "/shared/rulesets",
            meshStateDirectory: "/shared/mesh"
        )
        XCTAssertNotEqual(fp1, fpConfigChanged)
    }

    func testMacOSFingerprintTracksDaemonModeSecretsAndConfig() {
        var config = AppConfig()
        config.nodes = [TsubasaNode(name: "SG-01", server: "198.51.100.2:443")]

        let userFP = RuntimeProfileFingerprint.macOSFingerprint(
            config: config,
            nodeSecretsRevision: 3,
            forPrivilegedDaemon: false,
            cacheFilePath: "/Users/test/Library/Caches/cache.db",
            meshStateDirectory: "/Users/test/mesh"
        )
        let daemonFP = RuntimeProfileFingerprint.macOSFingerprint(
            config: config,
            nodeSecretsRevision: 3,
            forPrivilegedDaemon: true,
            cacheFilePath: "cache.db",
            meshStateDirectory: "/Users/test/mesh"
        )
        XCTAssertNotEqual(userFP, daemonFP)

        let secretBumpedFP = RuntimeProfileFingerprint.macOSFingerprint(
            config: config,
            nodeSecretsRevision: 4,
            forPrivilegedDaemon: false,
            cacheFilePath: "/Users/test/Library/Caches/cache.db",
            meshStateDirectory: "/Users/test/mesh"
        )
        XCTAssertNotEqual(userFP, secretBumpedFP)

        config.settings.desktopNetwork.mixedPort = 7891
        let portChangedFP = RuntimeProfileFingerprint.macOSFingerprint(
            config: config,
            nodeSecretsRevision: 3,
            forPrivilegedDaemon: false,
            cacheFilePath: "/Users/test/Library/Caches/cache.db",
            meshStateDirectory: "/Users/test/mesh"
        )
        XCTAssertNotEqual(userFP, portChangedFP)
    }
}
