import Foundation

public enum TsubasaXConstants {
    public static let defaultAppBundleID = "io.github.shiyang1026.tsubasax.ios"
    public static let defaultTunnelBundleID = "io.github.shiyang1026.tsubasax.ios.packet-tunnel"
    public static let defaultAppGroupID = "group.io.github.shiyang1026.tsubasax"
    public static let keychainService = "io.github.shiyang1026.tsubasax"

    public static let groupDefault = "默认出口"
    public static let groupAI = "AI 专线"
    public static let groupDirectCN = "国内直连"
    public static let groupAuto = "自动选择"
    public static let groupFallback = "故障转移"
    public static let outboundDirect = "direct"
    public static let outboundBlock = "block"
    public static let meshEndpointTag = "mesh"
    public static let meshEndpointType = "tsubasa-mesh"
    public static let meshDNSTag = "mesh-dns"
    public static let meshDNSType = "tsubasa-mesh"
    public static let meshExitOutboundType = "tsubasa-mesh-exit"

    public static let dnsBootstrap = "dns-bootstrap"
    public static let dnsLocal = "dns-local"
    public static let dnsDirect = "dns-direct"
    public static let dnsRemote = "dns-remote"
    public static let dnsFakeIP = "dns-fakeip"

    public static let rulesetGeositeCN = "geosite-cn"
    public static let rulesetGeoIPCN = "geoip-cn"
    public static let rulesetGeositeAI = "geosite-ai"

    public static let defaultURLTest = "https://www.gstatic.com/generate_204"
    public static let defaultFakeIPv4 = "198.18.0.0/15"
    public static let defaultFakeIPv6 = "fc00::/18"
    public static let defaultFakeIPTTL = 1
    public static let localDomainSuffixes: [String] = [
        "localhost",
        "local",
        "lan",
        "home.arpa",
        "internal",
        "localdomain",
        "home",
        "corp",
        "intranet",
        "private",
    ]
    public static let defaultTunIPv4 = "172.19.0.1/30"
    public static let defaultTunIPv4DNS = "172.19.0.2"
    public static let defaultTunIPv6 = "fdfe:dcba:9876::1/126"
    public static let defaultIOSTunMTU: UInt32 = 4064
    public static let conservativeTunMTU: UInt32 = 1280
    public static let defaultIOSDNSCacheCapacity = 1024

    public static let maxLogStorageBytes: UInt64 = 50 * 1024 * 1024
    public static let logSegmentBytes: UInt64 = 10 * 1024 * 1024
    public static let maxLogSegments = 5
    public static let logRetentionDays = 7
    public static let maxRulesetCacheBytes: UInt64 = 32 * 1024 * 1024
    public static let maxDiagnosticBundleBytes = 20 * 1024 * 1024

    public static let extensionMemoryHardLimitMiB = 50
    public static let extensionMemorySafetyMarginMiB = 8
    public static let extensionMemoryHardLimitBytes = Int64(extensionMemoryHardLimitMiB) * 1024 * 1024
    public static let extensionMemoryWarningBytes: Int64 = 32 * 1024 * 1024
    public static let extensionMemoryCriticalBytes: Int64 = 36 * 1024 * 1024
    public static let maxExtensionCacheDBBytes: UInt64 = 8 * 1024 * 1024

    public static var defaultMeshEnableDHT: Bool {
        #if os(iOS)
        false
        #else
        true
        #endif
    }

    public static let reservedOutboundTags: Set<String> = [
        outboundDirect,
        outboundBlock,
        groupDefault,
        groupAI,
        groupDirectCN,
        groupAuto,
        groupFallback,
    ]

    public static func resolvedAppGroupID(bundle: Bundle = .main) -> String {
        if let value = bundle.object(forInfoDictionaryKey: "TsubasaXAppGroupID") as? String,
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return defaultAppGroupID
    }

    public static func resolvedTunnelBundleID(bundle: Bundle = .main) -> String {
        if let value = bundle.object(forInfoDictionaryKey: "TsubasaXTunnelBundleID") as? String,
           !value.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        {
            return value.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if let appID = bundle.bundleIdentifier, !appID.isEmpty, !appID.hasSuffix(".packet-tunnel") {
            return "\(appID).packet-tunnel"
        }
        return defaultTunnelBundleID
    }
}

public struct TsubasaXContainerPaths: Sendable {
    public let sharedRoot: URL
    public let privateRoot: URL
    public let privateCacheRoot: URL

    public init(sharedRoot: URL, privateRoot: URL, privateCacheRoot: URL) {
        self.sharedRoot = sharedRoot
        self.privateRoot = privateRoot
        self.privateCacheRoot = privateCacheRoot
    }

    public static func resolve(
        appGroupID: String = TsubasaXConstants.resolvedAppGroupID(),
        fileManager: FileManager = .default
    ) -> TsubasaXContainerPaths {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask).first
            ?? fileManager.temporaryDirectory
        let privateRoot = appSupport.appendingPathComponent("TsubasaX", isDirectory: true)
        let privateCacheRoot = caches.appendingPathComponent("TsubasaX", isDirectory: true)
        let sharedRoot = fileManager.containerURL(forSecurityApplicationGroupIdentifier: appGroupID)
            ?? privateRoot.appendingPathComponent("SharedFallback", isDirectory: true)
        return TsubasaXContainerPaths(
            sharedRoot: sharedRoot,
            privateRoot: privateRoot,
            privateCacheRoot: privateCacheRoot
        )
    }

    public var appConfigURL: URL {
        privateRoot.appendingPathComponent("config.json")
    }

    public var appLastGoodConfigURL: URL {
        privateRoot.appendingPathComponent("config.last-good.json")
    }

    public var appLogsDirectory: URL {
        privateCacheRoot.appendingPathComponent("logs", isDirectory: true)
    }

    // Keep bbolt cache.db strictly inside the extension's private container to prevent iOS 0xdead10cc kills.
    public var extensionCacheDBURL: URL {
        privateCacheRoot.appendingPathComponent("cache.db")
    }

    public var extensionWorkingDirectory: URL {
        privateCacheRoot.appendingPathComponent("work", isDirectory: true)
    }

    public var extensionWorkingCacheDBURL: URL {
        extensionWorkingDirectory.appendingPathComponent("cache.db")
    }

    public var extensionTempDirectory: URL {
        privateCacheRoot.appendingPathComponent("tmp", isDirectory: true)
    }

    public var extensionLogsDirectory: URL {
        privateCacheRoot.appendingPathComponent("ext-logs", isDirectory: true)
    }

    // Lock-free atomically swapped files in App Group container.
    public var sharedRuntimeProfileURL: URL {
        sharedRoot.appendingPathComponent("runtime-profile.json")
    }

    public var sharedRuntimeMetaURL: URL {
        sharedRoot.appendingPathComponent("runtime-meta.json")
    }

    public var sharedRulesetsDirectory: URL {
        sharedRoot.appendingPathComponent("rulesets", isDirectory: true)
    }

    public var sharedWidgetSnapshotURL: URL {
        sharedRoot.appendingPathComponent("widget-status.json")
    }

    public var sharedStatusSnapshotURL: URL {
        sharedRoot.appendingPathComponent("status-snapshot.json")
    }

    public var sharedSentinelURL: URL {
        sharedRoot.appendingPathComponent("extension-sentinel.json")
    }

    public var sharedCrashHistoryURL: URL {
        sharedRoot.appendingPathComponent("crash-history.json")
    }

    public var sharedGoCrashLogURL: URL {
        sharedRoot.appendingPathComponent("tsubasax-go-crash.log")
    }

    public var sharedExtensionLogTailURL: URL {
        sharedRoot.appendingPathComponent("ext-log-tail.jsonl")
    }

    public var sharedMeshStateDirectory: URL {
        sharedRoot.appendingPathComponent("mesh", isDirectory: true)
    }

    public func ensureMeshStateDirectory(fileManager: FileManager = .default) {
        try? fileManager.createDirectory(at: sharedMeshStateDirectory, withIntermediateDirectories: true)
        try? fileManager.setAttributes(
            [.posixPermissions: NSNumber(value: 0o700)],
            ofItemAtPath: sharedMeshStateDirectory.path
        )
    }
}
