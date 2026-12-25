import Foundation

public final class TsubasaXRollingLogStore: @unchecked Sendable {
    private let directory: URL
    private let prefix: String
    private let maxSegmentBytes: UInt64
    private let maxTotalBytes: UInt64
    private let retentionDays: Int
    private let lock = NSLock()
    private let encoder: JSONEncoder
    private let fileManager: FileManager
    private var rotateSequence: UInt64 = 0

    public init(
        directory: URL,
        prefix: String = "tsubasax",
        maxSegmentBytes: UInt64 = TsubasaXConstants.logSegmentBytes,
        maxTotalBytes: UInt64 = TsubasaXConstants.maxLogStorageBytes,
        retentionDays: Int = TsubasaXConstants.logRetentionDays,
        fileManager: FileManager = .default
    ) {
        self.directory = directory
        self.prefix = prefix
        self.maxSegmentBytes = max(4096, maxSegmentBytes)
        self.maxTotalBytes = max(self.maxSegmentBytes, maxTotalBytes)
        self.retentionDays = max(1, retentionDays)
        self.fileManager = fileManager
        let enc = JSONEncoder()
        enc.dateEncodingStrategy = .iso8601
        enc.outputFormatting = [.sortedKeys]
        encoder = enc
    }

    public func append(_ entry: TsubasaXLogEntry) {
        lock.lock()
        defer { lock.unlock() }
        guard let encoded = try? encoder.encode(entry) else { return }
        var line = encoded
        line.append(0x0A)
        appendLocked(line)
    }

    public func pruneExpiredAndExcess(now: Date = Date()) {
        lock.lock()
        defer { lock.unlock() }
        pruneLocked(now: now)
    }

    public func totalStorageBytes() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return listLogFilesLocked().reduce(UInt64(0)) { $0 + $1.size }
    }

    public func readRecentEntries(maxBytes: Int) -> [String] {
        lock.lock()
        defer { lock.unlock() }

        let files = listLogFilesLocked().sorted { $0.modified < $1.modified }
        var chunks: [String] = []
        var remaining = max(0, maxBytes)

        for file in files.reversed() where remaining > 0 {
            guard let data = try? Data(contentsOf: file.url, options: .mappedIfSafe) else { continue }
            let slice = data.count <= remaining ? data : data.suffix(remaining)
            remaining -= slice.count
            chunks.append(decodeUTF8Tail(slice))
        }
        return chunks.reversed()
    }

    private func decodeUTF8Tail(_ data: Data) -> String {
        guard !data.isEmpty else { return "" }
        var start = data.startIndex
        // Advance past truncated UTF-8 continuation bytes (10xxxxxx) so multi-byte characters are preserved.
        while start < data.endIndex, (data[start] & 0xC0) == 0x80 {
            data.formIndex(after: &start)
        }
        return String(bytes: data[start..<data.endIndex], encoding: .utf8) ?? ""
    }

    public func removeAll() {
        lock.lock()
        defer { lock.unlock() }
        for item in listLogFilesLocked() {
            try? fileManager.removeItem(at: item.url)
        }
    }

    private func appendLocked(_ line: Data) {
        do {
            try fileManager.createDirectory(at: directory, withIntermediateDirectories: true)
        } catch {
            return
        }

        let activeURL = directory.appendingPathComponent("\(prefix).current.jsonl")
        let currentSize = fileSize(at: activeURL)
        if currentSize > 0, currentSize + UInt64(line.count) > maxSegmentBytes {
            rotateLocked(activeURL: activeURL)
        }

        // Open, write, and immediately close so no long-lived file descriptor lingers during suspension.
        if !fileManager.fileExists(atPath: activeURL.path) {
            fileManager.createFile(atPath: activeURL.path, contents: line)
            return
        }
        guard let handle = try? FileHandle(forWritingTo: activeURL) else { return }
        defer { try? handle.close() }
        _ = try? handle.seekToEnd()
        try? handle.write(contentsOf: line)
    }

    private func rotateLocked(activeURL: URL) {
        rotateSequence &+= 1
        let stamp = Int64(Date().timeIntervalSince1970 * 1000)
        let archivedURL = directory.appendingPathComponent("\(prefix)-\(stamp)-\(rotateSequence).jsonl")
        try? fileManager.moveItem(at: activeURL, to: archivedURL)
        pruneLocked(now: Date())
    }

    private func pruneLocked(now: Date) {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 86400)
        let files = listLogFilesLocked()
        var kept: [LogFileInfo] = []

        for file in files {
            if file.modified < cutoff {
                try? fileManager.removeItem(at: file.url)
            } else {
                kept.append(file)
            }
        }

        kept.sort { $0.modified < $1.modified }
        var total = kept.reduce(UInt64(0)) { $0 + $1.size }
        for file in kept where total > maxTotalBytes {
            try? fileManager.removeItem(at: file.url)
            total = total >= file.size ? total - file.size : 0
        }
    }

    private struct LogFileInfo {
        let url: URL
        let size: UInt64
        let modified: Date
    }

    private func listLogFilesLocked() -> [LogFileInfo] {
        guard let urls = try? fileManager.contentsOfDirectory(
            at: directory,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var result: [LogFileInfo] = []
        for url in urls where url.pathExtension == "jsonl" && url.lastPathComponent.hasPrefix(prefix) {
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = UInt64(values?.fileSize ?? 0)
            let modified = values?.contentModificationDate ?? Date.distantPast
            result.append(LogFileInfo(url: url, size: size, modified: modified))
        }
        return result
    }

    private func fileSize(at url: URL) -> UInt64 {
        let values = try? url.resourceValues(forKeys: [.fileSizeKey])
        return UInt64(values?.fileSize ?? 0)
    }
}
