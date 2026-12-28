import Foundation

public struct ExtensionStorageFootprint: Sendable, Equatable {
    public let cacheDBBytes: UInt64
    public let rulesetsBytes: UInt64

    public init(cacheDBBytes: UInt64, rulesetsBytes: UInt64) {
        self.cacheDBBytes = cacheDBBytes
        self.rulesetsBytes = rulesetsBytes
    }

    public func logContext() -> [String: String] {
        [
            "cache_db": ByteRateFormatter.formatBytes(cacheDBBytes),
            "cache_db_bytes": "\(cacheDBBytes)",
            "rulesets": ByteRateFormatter.formatBytes(rulesetsBytes),
            "rulesets_bytes": "\(rulesetsBytes)",
        ]
    }
}

public struct CacheDBResetResult: Sendable, Equatable {
    public let didReset: Bool
    public let previousBytes: UInt64
    public let removedFileNames: [String]

    public init(didReset: Bool, previousBytes: UInt64, removedFileNames: [String] = []) {
        self.didReset = didReset
        self.previousBytes = previousBytes
        self.removedFileNames = removedFileNames
    }
}

public enum ExtensionCacheMaintenance {
    private static let sidecarSuffixes = ["-wal", "-shm", ".lock"]

    public static func resetOversizedCacheDBIfNeeded(
        paths: TsubasaXContainerPaths,
        maxBytes: UInt64 = TsubasaXConstants.maxExtensionCacheDBBytes,
        fileManager: FileManager = .default
    ) -> CacheDBResetResult {
        resetOversizedCacheDBIfNeeded(
            cacheFileURLs: [paths.extensionWorkingCacheDBURL, paths.extensionCacheDBURL],
            maxBytes: maxBytes,
            fileManager: fileManager
        )
    }

    public static func resetOversizedCacheDBIfNeeded(
        cacheFileURLs: [URL],
        maxBytes: UInt64 = TsubasaXConstants.maxExtensionCacheDBBytes,
        fileManager: FileManager = .default
    ) -> CacheDBResetResult {
        let targets = deduplicatedURLs(cacheFileURLs)
        var totalRemovedBytes: UInt64 = 0
        var removedNames: [String] = []

        for baseURL in targets {
            let group = cacheGroupURLs(for: baseURL)
            let groupBytes = sumFileBytes(group, fileManager: fileManager)
            guard groupBytes > maxBytes else { continue }
            var removedAny = false
            for fileURL in group where fileManager.fileExists(atPath: fileURL.path) {
                do {
                    try fileManager.removeItem(at: fileURL)
                    removedNames.append(fileURL.lastPathComponent)
                    removedAny = true
                } catch {
                    continue
                }
            }
            if removedAny {
                totalRemovedBytes &+= groupBytes
            }
        }

        return CacheDBResetResult(
            didReset: !removedNames.isEmpty,
            previousBytes: totalRemovedBytes,
            removedFileNames: removedNames
        )
    }

    public static func storageFootprint(
        paths: TsubasaXContainerPaths,
        fileManager: FileManager = .default
    ) -> ExtensionStorageFootprint {
        let cacheFiles = deduplicatedURLs([paths.extensionWorkingCacheDBURL, paths.extensionCacheDBURL])
            .flatMap { cacheGroupURLs(for: $0) }
        let cacheBytes = sumFileBytes(cacheFiles, fileManager: fileManager)
        let rulesetsBytes = directoryFileBytes(at: paths.sharedRulesetsDirectory, fileManager: fileManager)
        return ExtensionStorageFootprint(cacheDBBytes: cacheBytes, rulesetsBytes: rulesetsBytes)
    }

    private static func cacheGroupURLs(for baseURL: URL) -> [URL] {
        let basePath = baseURL.path
        return [baseURL] + sidecarSuffixes.map { URL(fileURLWithPath: basePath + $0) }
    }

    private static func deduplicatedURLs(_ urls: [URL]) -> [URL] {
        var seen = Set<String>()
        var result: [URL] = []
        for url in urls {
            let key = url.standardizedFileURL.path
            if seen.insert(key).inserted {
                result.append(url)
            }
        }
        return result
    }

    private static func sumFileBytes(_ urls: [URL], fileManager: FileManager) -> UInt64 {
        var total: UInt64 = 0
        for url in urls {
            if let attrs = try? fileManager.attributesOfItem(atPath: url.path),
               let size = attrs[.size] as? NSNumber
            {
                total &+= size.uint64Value
            }
        }
        return total
    }

    private static func directoryFileBytes(at directory: URL, fileManager: FileManager) -> UInt64 {
        guard let enumerator = fileManager.enumerator(
            at: directory,
            includingPropertiesForKeys: [.isRegularFileKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        var total: UInt64 = 0
        for case let fileURL as URL in enumerator {
            guard let values = try? fileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize,
                  size > 0
            else {
                continue
            }
            total &+= UInt64(size)
        }
        return total
    }
}

public enum ExtensionMemoryReclaimGate {
    public static let criticalCooldownSeconds: TimeInterval = 5
    public static let warningCooldownSeconds: TimeInterval = 10

    public static func shouldReclaim(
        isCritical: Bool,
        origin: String,
        footprintBytes: UInt64,
        elapsedSeconds: TimeInterval
    ) -> Bool {
        let threshold = UInt64(
            isCritical
                ? TsubasaXConstants.extensionMemoryCriticalBytes
                : TsubasaXConstants.extensionMemoryWarningBytes
        )
        let dispatchOrigin = isCritical ? "dispatch_source_critical" : "dispatch_source_warning"
        if origin == dispatchOrigin, footprintBytes > 0, footprintBytes < threshold {
            return false
        }
        let cooldown = isCritical ? criticalCooldownSeconds : warningCooldownSeconds
        return elapsedSeconds >= cooldown
    }
}
