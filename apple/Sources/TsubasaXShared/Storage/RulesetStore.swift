import CryptoKit
import Foundation

public struct RulesetSourceSpec: Sendable, Equatable {
    public let tag: String
    public let url: URL

    public init(tag: String, url: URL) {
        self.tag = tag
        self.url = url
    }

    private static let geositeCNURL =
        "https://raw.githubusercontent.com/SagerNet/sing-geosite/rule-set/geosite-cn.srs"
    private static let geoIPCNURL =
        "https://raw.githubusercontent.com/SagerNet/sing-geoip/rule-set/geoip-cn.srs"
    private static let geositeAIURL =
        "https://raw.githubusercontent.com/MetaCubeX/meta-rules-dat/sing/geo/geosite/category-ai-!cn.srs"

    public static let defaults: [RulesetSourceSpec] = [
        RulesetSourceSpec(
            tag: TsubasaXConstants.rulesetGeositeCN,
            url: URL(string: geositeCNURL) ?? URL(fileURLWithPath: "/")
        ),
        RulesetSourceSpec(
            tag: TsubasaXConstants.rulesetGeoIPCN,
            url: URL(string: geoIPCNURL) ?? URL(fileURLWithPath: "/")
        ),
        RulesetSourceSpec(
            tag: TsubasaXConstants.rulesetGeositeAI,
            url: URL(string: geositeAIURL) ?? URL(fileURLWithPath: "/")
        ),
    ]
}

public enum RulesetStoreError: LocalizedError {
    case invalidSourceURL
    case downloadFailed(Int)
    case exceedsBudget(UInt64)
    case validationFailed(String)

    public var errorDescription: String? {
        switch self {
        case .invalidSourceURL:
            return "规则集下载地址无效"
        case let .downloadFailed(code):
            return "规则集下载失败（HTTP \(code)）"
        case let .exceedsBudget(limit):
            return "规则集缓存超过 \(ByteRateFormatter.formatDecimalBytes(limit)) 上限"
        case let .validationFailed(reason):
            return "规则集二进制校验失败：\(reason)"
        }
    }
}

public struct RulesetManifest: Codable, Sendable, Equatable {
    public var records: [RulesetRecord]

    public init(records: [RulesetRecord] = []) {
        self.records = records
    }
}

public final class RulesetStore: @unchecked Sendable {
    private let directory: URL
    private let maxBudgetBytes: UInt64
    private let fileManager: FileManager
    private let lock = NSLock()

    public init(
        directory: URL,
        maxBudgetBytes: UInt64 = TsubasaXConstants.maxRulesetCacheBytes,
        fileManager: FileManager = .default
    ) {
        self.directory = directory
        self.maxBudgetBytes = maxBudgetBytes
        self.fileManager = fileManager
    }

    public var manifestURL: URL {
        directory.appendingPathComponent("manifest.json")
    }

    public func fileURL(for tag: String) -> URL {
        directory.appendingPathComponent("\(tag).srs")
    }

    public func backupURL(for tag: String) -> URL {
        directory.appendingPathComponent("\(tag).srs.prev")
    }

    public func hasBackup(for tag: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return fileManager.fileExists(atPath: backupURL(for: tag).path)
    }

    public func loadRecords() -> [RulesetRecord] {
        lock.lock()
        defer { lock.unlock() }
        return loadRecordsLocked()
    }

    public func totalCachedBytes() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return totalCachedBytesLocked()
    }

    public func stageAndReplace(
        tag: String,
        url: String,
        data: Data,
        etag: String?,
        validator: (Data) throws -> Void
    ) throws -> RulesetRecord {
        do {
            try validator(data)
        } catch {
            throw RulesetStoreError.validationFailed(error.localizedDescription)
        }

        lock.lock()
        defer { lock.unlock() }
        try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)

        let target = fileURL(for: tag)
        let backup = backupURL(for: tag)
        // Replacing target moves the old target into .prev (replacing any prior .prev),
        // so the net directory delta is data.count - existingBackupSize.
        let existingBytes = totalCachedBytesLocked()
        let existingBackupSize = fileSize(at: backup)
        let projected = existingBytes >= existingBackupSize
            ? (existingBytes - existingBackupSize + UInt64(data.count))
            : UInt64(data.count)
        guard projected <= maxBudgetBytes else {
            throw RulesetStoreError.exceedsBudget(maxBudgetBytes)
        }

        if fileManager.fileExists(atPath: target.path),
           let previous = try? Data(contentsOf: target)
        {
            try AtomicFileStore.writeAtomic(previous, to: backup, fileManager: fileManager)
        }

        try AtomicFileStore.writeAtomic(data, to: target, fileManager: fileManager)

        let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        let now = Date()
        let record = RulesetRecord(
            tag: tag,
            path: target.path,
            url: url,
            origin: "remote",
            sha256: digest,
            etag: etag,
            size: Int64(data.count),
            updatedAt: now,
            lastAttemptAt: now,
            lastError: nil
        )
        try upsertRecordLocked(record)
        return record
    }
}

public extension RulesetStore {
    @discardableResult
    func rollbackToPrevious(tag: String) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        let backup = backupURL(for: tag)
        let target = fileURL(for: tag)
        guard fileManager.fileExists(atPath: backup.path),
              let data = try? Data(contentsOf: backup)
        else {
            return false
        }
        do {
            try AtomicFileStore.writeAtomic(data, to: target, fileManager: fileManager)
            try? fileManager.removeItem(at: backup)
            let digest = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
            let now = Date()
            let existing = loadRecordsLocked().first(where: { $0.tag == tag })
            let record = RulesetRecord(
                tag: tag,
                path: target.path,
                url: existing?.url ?? "",
                origin: "rollback",
                sha256: digest,
                etag: nil,
                size: Int64(data.count),
                updatedAt: now,
                lastAttemptAt: now,
                lastError: nil
            )
            try? upsertRecordLocked(record)
            return true
        } catch {
            return false
        }
    }

    func markChecked(tag: String) {
        lock.lock()
        defer { lock.unlock() }
        var records = loadRecordsLocked()
        guard let idx = records.firstIndex(where: { $0.tag == tag }) else { return }
        let old = records[idx]
        let now = Date()
        records[idx] = RulesetRecord(
            tag: old.tag,
            path: old.path,
            url: old.url,
            origin: old.origin,
            sha256: old.sha256,
            etag: old.etag,
            size: old.size,
            updatedAt: now,
            lastAttemptAt: now,
            lastError: nil
        )
        try? AtomicFileStore.encodeAndWriteAtomic(
            RulesetManifest(records: records),
            to: manifestURL,
            fileManager: fileManager
        )
    }

    func recordFailure(tag: String, url: String, errorMessage: String) {
        lock.lock()
        defer { lock.unlock() }
        var records = loadRecordsLocked()
        let now = Date()
        if let idx = records.firstIndex(where: { $0.tag == tag }) {
            let old = records[idx]
            records[idx] = RulesetRecord(
                tag: old.tag,
                path: old.path,
                url: old.url.isEmpty ? url : old.url,
                origin: old.origin,
                sha256: old.sha256,
                etag: old.etag,
                size: old.size,
                updatedAt: old.updatedAt,
                lastAttemptAt: now,
                lastError: errorMessage
            )
        } else {
            let fallbackRecord = RulesetRecord(
                tag: tag,
                path: fileURL(for: tag).path,
                url: url,
                origin: "unavailable",
                sha256: "",
                etag: nil,
                size: 0,
                updatedAt: Date.distantPast,
                lastAttemptAt: now,
                lastError: errorMessage
            )
            records.append(fallbackRecord)
        }
        try? AtomicFileStore.encodeAndWriteAtomic(
            RulesetManifest(records: records),
            to: manifestURL,
            fileManager: fileManager
        )
    }

    func removeRecord(tag: String) {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: fileURL(for: tag))
        try? fileManager.removeItem(at: backupURL(for: tag))
        try? fileManager.removeItem(at: directory.appendingPathComponent("\(tag).json"))
        var records = loadRecordsLocked()
        records.removeAll { $0.tag == tag }
        try? AtomicFileStore.encodeAndWriteAtomic(
            RulesetManifest(records: records),
            to: manifestURL,
            fileManager: fileManager
        )
    }

    func removeBackups() {
        lock.lock()
        defer { lock.unlock() }
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return
        }
        for url in urls where url.lastPathComponent.hasSuffix(".srs.prev") {
            try? fileManager.removeItem(at: url)
        }
    }

    func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        try? fileManager.removeItem(at: directory)
    }

    private func loadRecordsLocked() -> [RulesetRecord] {
        guard let manifest = try? AtomicFileStore.readAndDecode(RulesetManifest.self, from: manifestURL) else {
            return []
        }
        return manifest.records
    }

    private func totalCachedBytesLocked() -> UInt64 {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else {
            return 0
        }
        return urls.reduce(UInt64(0)) { acc, url in
            let name = url.lastPathComponent
            guard name.hasSuffix(".srs") || name.hasSuffix(".srs.prev") else {
                return acc
            }
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return acc + UInt64(max(0, size))
        }
    }

    private func upsertRecordLocked(_ record: RulesetRecord) throws {
        var records = loadRecordsLocked()
        if let idx = records.firstIndex(where: { $0.tag == record.tag }) {
            records[idx] = record
        } else {
            records.append(record)
        }
        try AtomicFileStore.encodeAndWriteAtomic(
            RulesetManifest(records: records),
            to: manifestURL,
            fileManager: fileManager
        )
    }

    private func fileSize(at url: URL) -> UInt64 {
        let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
        return UInt64(max(0, size))
    }
}
