import CryptoKit
import Foundation

public struct CachedRenderedCoreConfig: Sendable, Equatable {
    public let fingerprint: String
    public let forPrivilegedDaemon: Bool
    public let jsonData: Data

    public init(fingerprint: String, forPrivilegedDaemon: Bool, jsonData: Data) {
        self.fingerprint = fingerprint
        self.forPrivilegedDaemon = forPrivilegedDaemon
        self.jsonData = jsonData
    }
}

public enum RuntimeProfileFingerprint {
    private static let configEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()

    public static func iosFingerprint(
        config: AppConfig,
        rulesets: [RulesetRecord],
        nodeSecretsRevision: UInt64,
        rulesetDirectory: String,
        meshStateDirectory: String
    ) -> String {
        var hasher = SHA256()
        hashCommonConfig(config, nodeSecretsRevision: nodeSecretsRevision, into: &hasher)
        hashString("ios", into: &hasher)
        hashString(rulesetDirectory, into: &hasher)
        hashString(meshStateDirectory, into: &hasher)

        let sortedRulesets = rulesets.sorted { $0.tag < $1.tag }
        for record in sortedRulesets {
            hashString(record.tag, into: &hasher)
            hashString(record.sha256, into: &hasher)
            hashString("\(record.size)", into: &hasher)
            hashString("\(record.updatedAt.timeIntervalSinceReferenceDate)", into: &hasher)
        }
        return hexDigest(hasher.finalize())
    }

    public static func macOSFingerprint(
        config: AppConfig,
        nodeSecretsRevision: UInt64,
        forPrivilegedDaemon: Bool,
        cacheFilePath: String,
        meshStateDirectory: String
    ) -> String {
        var hasher = SHA256()
        hashCommonConfig(config, nodeSecretsRevision: nodeSecretsRevision, into: &hasher)
        hashString("macos", into: &hasher)
        hashString(forPrivilegedDaemon ? "daemon" : "user", into: &hasher)
        hashString(cacheFilePath, into: &hasher)
        hashString(meshStateDirectory, into: &hasher)
        return hexDigest(hasher.finalize())
    }

    private static func hashCommonConfig(
        _ config: AppConfig,
        nodeSecretsRevision: UInt64,
        into hasher: inout SHA256
    ) {
        if let encoded = try? configEncoder.encode(config) {
            hasher.update(data: encoded)
        }
        hashString("|rev=\(nodeSecretsRevision)|", into: &hasher)
    }

    private static func hashString(_ text: String, into hasher: inout SHA256) {
        hasher.update(data: Data(text.utf8))
        hasher.update(data: Data([0x1F]))
    }

    private static func hexDigest(_ digest: SHA256.Digest) -> String {
        digest.map { String(format: "%02x", $0) }.joined()
    }
}
