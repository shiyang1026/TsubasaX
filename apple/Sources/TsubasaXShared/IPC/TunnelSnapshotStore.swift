import Foundation

public struct TunnelSharedStatusSnapshot: Codable, Sendable, Equatable {
    public let updatedAt: Date
    public let state: ConnectionLifecycleState
    public let outboundMode: OutboundMode
    public let selectedDefault: String
    public let processFootprintBytes: UInt64
    public let lastError: String?

    public init(
        updatedAt: Date = Date(),
        state: ConnectionLifecycleState,
        outboundMode: OutboundMode = .rule,
        selectedDefault: String = "",
        processFootprintBytes: UInt64 = 0,
        lastError: String? = nil
    ) {
        self.updatedAt = updatedAt
        self.state = state
        self.outboundMode = outboundMode
        self.selectedDefault = selectedDefault
        self.processFootprintBytes = processFootprintBytes
        self.lastError = lastError
    }
}

public struct ExtensionSentinel: Codable, Sendable, Equatable {
    public let pid: Int32
    public let startedAt: Date
    public let lastFootprintBytes: UInt64
    public let cleanShutdown: Bool
    public let stopReason: Int?
    public let lastCleanStopReason: Int?
    public let lastCleanStopAt: Date?
    public let minAvailableMemoryBytes: UInt64?
    public let heldAtMinAvailableBytes: UInt64?

    public init(
        pid: Int32,
        startedAt: Date = Date(),
        lastFootprintBytes: UInt64 = 0,
        cleanShutdown: Bool = false,
        stopReason: Int? = nil,
        lastCleanStopReason: Int? = nil,
        lastCleanStopAt: Date? = nil,
        minAvailableMemoryBytes: UInt64? = nil,
        heldAtMinAvailableBytes: UInt64? = nil
    ) {
        self.pid = pid
        self.startedAt = startedAt
        self.lastFootprintBytes = lastFootprintBytes
        self.cleanShutdown = cleanShutdown
        self.stopReason = stopReason
        self.lastCleanStopReason = lastCleanStopReason
        self.lastCleanStopAt = lastCleanStopAt
        self.minAvailableMemoryBytes = minAvailableMemoryBytes
        self.heldAtMinAvailableBytes = heldAtMinAvailableBytes
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        pid = try c.decode(Int32.self, forKey: .pid)
        startedAt = try c.decode(Date.self, forKey: .startedAt)
        lastFootprintBytes = try c.decodeIfPresent(UInt64.self, forKey: .lastFootprintBytes) ?? 0
        cleanShutdown = try c.decodeIfPresent(Bool.self, forKey: .cleanShutdown) ?? false
        stopReason = try c.decodeIfPresent(Int.self, forKey: .stopReason)
        lastCleanStopReason = try c.decodeIfPresent(Int.self, forKey: .lastCleanStopReason)
        lastCleanStopAt = try c.decodeIfPresent(Date.self, forKey: .lastCleanStopAt)
        minAvailableMemoryBytes = try c.decodeIfPresent(UInt64.self, forKey: .minAvailableMemoryBytes)
        heldAtMinAvailableBytes = try c.decodeIfPresent(UInt64.self, forKey: .heldAtMinAvailableBytes)
    }

    public var effectiveCleanStopReason: Int? {
        if let lastCleanStopReason {
            return lastCleanStopReason
        }
        return cleanShutdown ? stopReason : nil
    }
}

public struct CrashHistoryRecord: Codable, Sendable, Equatable {
    public var abnormalExitTimestamps: [Date]
    public var circuitTrippedUntil: Date?
    public var lastSummary: String?

    public init(
        abnormalExitTimestamps: [Date] = [],
        circuitTrippedUntil: Date? = nil,
        lastSummary: String? = nil
    ) {
        self.abnormalExitTimestamps = abnormalExitTimestamps
        self.circuitTrippedUntil = circuitTrippedUntil
        self.lastSummary = lastSummary
    }
}

public struct CrashLoopDecision: Sendable, Equatable {
    public let detectedPreviousCrash: Bool
    public let circuitTripped: Bool
    public let recentCrashCount: Int
    public let summary: String?

    public init(
        detectedPreviousCrash: Bool,
        circuitTripped: Bool,
        recentCrashCount: Int,
        summary: String?
    ) {
        self.detectedPreviousCrash = detectedPreviousCrash
        self.circuitTripped = circuitTripped
        self.recentCrashCount = recentCrashCount
        self.summary = summary
    }
}

// Lock-free atomic snapshot & crash-loop breaker backed by App Group files (zero SQLite/flock usage).
public final class TunnelStateCoordinator: @unchecked Sendable {
    private static let memorySampleStepBytes: UInt64 = 1 * 1024 * 1024
    private static let maxGoCrashSummaryCharacters = 1000

    private let paths: TsubasaXContainerPaths
    private let windowSeconds: TimeInterval
    private let maxAbnormalExitsInWindow: Int
    private let cooldownSeconds: TimeInterval
    private let fileManager: FileManager

    public init(
        paths: TsubasaXContainerPaths,
        windowSeconds: TimeInterval = 60,
        maxAbnormalExitsInWindow: Int = 3,
        cooldownSeconds: TimeInterval = 120,
        fileManager: FileManager = .default
    ) {
        self.paths = paths
        self.windowSeconds = windowSeconds
        self.maxAbnormalExitsInWindow = max(1, maxAbnormalExitsInWindow)
        self.cooldownSeconds = cooldownSeconds
        self.fileManager = fileManager
    }

    public func writeStatusSnapshot(_ snapshot: TunnelSharedStatusSnapshot) {
        try? AtomicFileStore.encodeAndWriteAtomic(
            snapshot,
            to: paths.sharedStatusSnapshotURL,
            fileManager: fileManager
        )
    }

    public func readStatusSnapshot() -> TunnelSharedStatusSnapshot? {
        try? AtomicFileStore.readAndDecode(
            TunnelSharedStatusSnapshot.self,
            from: paths.sharedStatusSnapshotURL
        )
    }

    public func readCrashHistory() -> CrashHistoryRecord {
        (try? AtomicFileStore.readAndDecode(CrashHistoryRecord.self, from: paths.sharedCrashHistoryURL))
            ?? CrashHistoryRecord()
    }

    public func readExtensionSentinel() -> ExtensionSentinel? {
        try? AtomicFileStore.readAndDecode(ExtensionSentinel.self, from: paths.sharedSentinelURL)
    }

    // Consumes any pending clean-stop marker after app disarm or before a new user connect while
    // preserving unclean sentinels (cleanShutdown == false) so Jetsam OOM detection stays intact.
    public func consumeCleanStopMarker() {
        guard let existing = readExtensionSentinel() else { return }
        if existing.cleanShutdown {
            try? fileManager.removeItem(at: paths.sharedSentinelURL)
            return
        }
        guard existing.lastCleanStopReason != nil || existing.lastCleanStopAt != nil else {
            return
        }
        let updated = ExtensionSentinel(
            pid: existing.pid,
            startedAt: existing.startedAt,
            lastFootprintBytes: existing.lastFootprintBytes,
            cleanShutdown: false,
            stopReason: existing.stopReason,
            lastCleanStopReason: nil,
            lastCleanStopAt: nil,
            minAvailableMemoryBytes: existing.minAvailableMemoryBytes,
            heldAtMinAvailableBytes: existing.heldAtMinAvailableBytes
        )
        try? AtomicFileStore.encodeAndWriteAtomic(
            updated,
            to: paths.sharedSentinelURL,
            fileManager: fileManager
        )
    }

    public func resetCrashHistory() {
        try? fileManager.removeItem(at: paths.sharedCrashHistoryURL)
        try? fileManager.removeItem(at: paths.sharedSentinelURL)
        try? fileManager.removeItem(at: paths.sharedGoCrashLogURL)
    }

    // Checks whether the previous extension run vanished without stopTunnel (e.g. Jetsam OOM kill)
    // and enforces a sliding-window circuit breaker to stop On-Demand infinite restart loops.
    public func evaluateAndMarkExtensionStart(
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        now: Date = Date()
    ) -> CrashLoopDecision {
        var history = readCrashHistory()
        var detectedCrash = false
        var summary: String?
        let previousSentinel = readExtensionSentinel()
        let carriedCleanStopReason = previousSentinel?.effectiveCleanStopReason
        let carriedCleanStopAt = previousSentinel?.lastCleanStopAt
            ?? (previousSentinel?.cleanShutdown == true ? previousSentinel?.startedAt : nil)

        if let prev = previousSentinel, !prev.cleanShutdown, prev.pid != pid {
            detectedCrash = true
            history.abnormalExitTimestamps.append(now)
            let goCrashSummary = consumeRedactedGoCrashSummary()
            summary = buildAbnormalExitSummary(previous: prev, goCrashSummary: goCrashSummary)
            history.lastSummary = summary
            // Mark the previous crash sentinel consumed so cooldown retries never double-count the same exit.
            let consumed = ExtensionSentinel(
                pid: prev.pid,
                startedAt: prev.startedAt,
                lastFootprintBytes: prev.lastFootprintBytes,
                cleanShutdown: true,
                stopReason: -2,
                lastCleanStopReason: carriedCleanStopReason,
                lastCleanStopAt: carriedCleanStopAt,
                minAvailableMemoryBytes: prev.minAvailableMemoryBytes,
                heldAtMinAvailableBytes: prev.heldAtMinAvailableBytes
            )
            try? AtomicFileStore.encodeAndWriteAtomic(
                consumed,
                to: paths.sharedSentinelURL,
                fileManager: fileManager
            )
        }

        let cutoff = now.addingTimeInterval(-windowSeconds)
        history.abnormalExitTimestamps.removeAll { $0 < cutoff }

        var tripped = false
        if let until = history.circuitTrippedUntil, until > now {
            tripped = true
            summary = history.lastSummary ?? "扩展短时间内连续异常退出，已触发保护性熔断"
        } else if history.abnormalExitTimestamps.count >= maxAbnormalExitsInWindow {
            tripped = true
            history.circuitTrippedUntil = now.addingTimeInterval(cooldownSeconds)
            summary = "扩展在 \(Int(windowSeconds)) 秒内异常重启 \(history.abnormalExitTimestamps.count) 次，已熔断自动重连"
            history.lastSummary = summary
        } else {
            history.circuitTrippedUntil = nil
        }

        try? AtomicFileStore.encodeAndWriteAtomic(
            history,
            to: paths.sharedCrashHistoryURL,
            fileManager: fileManager
        )

        if !tripped {
            let sentinel = ExtensionSentinel(
                pid: pid,
                startedAt: now,
                cleanShutdown: false,
                lastCleanStopReason: carriedCleanStopReason,
                lastCleanStopAt: carriedCleanStopAt
            )
            try? AtomicFileStore.encodeAndWriteAtomic(
                sentinel,
                to: paths.sharedSentinelURL,
                fileManager: fileManager
            )
        }

        return CrashLoopDecision(
            detectedPreviousCrash: detectedCrash,
            circuitTripped: tripped,
            recentCrashCount: history.abnormalExitTimestamps.count,
            summary: summary
        )
    }
}

public extension TunnelStateCoordinator {
    func updateRunningFootprint(_ bytes: UInt64, pid: Int32 = ProcessInfo.processInfo.processIdentifier) {
        let existing = readExtensionSentinel()
        let sentinel = ExtensionSentinel(
            pid: pid,
            startedAt: existing?.startedAt ?? Date(),
            lastFootprintBytes: bytes,
            cleanShutdown: false,
            lastCleanStopReason: existing?.lastCleanStopReason,
            lastCleanStopAt: existing?.lastCleanStopAt,
            minAvailableMemoryBytes: existing?.minAvailableMemoryBytes,
            heldAtMinAvailableBytes: existing?.heldAtMinAvailableBytes
        )
        try? AtomicFileStore.encodeAndWriteAtomic(
            sentinel,
            to: paths.sharedSentinelURL,
            fileManager: fileManager
        )
    }

    func updateRunningMemorySample(
        footprintBytes: UInt64,
        availableMemoryBytes: UInt64,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier
    ) {
        let existing = readExtensionSentinel()
        let sameRun = existing.map { $0.pid == pid && !$0.cleanShutdown } ?? false

        var nextMinAvailable = sameRun ? existing?.minAvailableMemoryBytes : nil
        var nextHeldAtMin = sameRun ? existing?.heldAtMinAvailableBytes : nil
        var shouldPersist = !sameRun

        if availableMemoryBytes > 0 {
            if let prevMin = nextMinAvailable {
                if availableMemoryBytes < prevMin,
                   prevMin - availableMemoryBytes >= Self.memorySampleStepBytes
                {
                    nextMinAvailable = availableMemoryBytes
                    nextHeldAtMin = footprintBytes
                    shouldPersist = true
                }
            } else {
                nextMinAvailable = availableMemoryBytes
                nextHeldAtMin = footprintBytes
                shouldPersist = true
            }
        }

        if !shouldPersist, let prevFootprint = existing?.lastFootprintBytes {
            let delta = max(footprintBytes, prevFootprint) - min(footprintBytes, prevFootprint)
            if (prevFootprint == 0 && footprintBytes > 0) || delta >= Self.memorySampleStepBytes {
                shouldPersist = true
            }
        }

        guard shouldPersist else { return }

        let sentinel = ExtensionSentinel(
            pid: pid,
            startedAt: sameRun ? (existing?.startedAt ?? Date()) : Date(),
            lastFootprintBytes: footprintBytes,
            cleanShutdown: false,
            lastCleanStopReason: existing?.lastCleanStopReason,
            lastCleanStopAt: existing?.lastCleanStopAt,
            minAvailableMemoryBytes: nextMinAvailable,
            heldAtMinAvailableBytes: nextHeldAtMin
        )
        try? AtomicFileStore.encodeAndWriteAtomic(
            sentinel,
            to: paths.sharedSentinelURL,
            fileManager: fileManager
        )
    }

    func recordStartupFailure(
        reason: String,
        lastFootprintBytes: UInt64,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        now: Date = Date()
    ) {
        var history = readCrashHistory()
        history.abnormalExitTimestamps.append(now)
        let cutoff = now.addingTimeInterval(-windowSeconds)
        history.abnormalExitTimestamps.removeAll { $0 < cutoff }
        let trimmed = reason.trimmingCharacters(in: .whitespacesAndNewlines)
        history.lastSummary = trimmed.isEmpty ? "隧道启动失败" : "隧道启动失败：\(trimmed)"
        if history.abnormalExitTimestamps.count >= maxAbnormalExitsInWindow {
            history.circuitTrippedUntil = now.addingTimeInterval(cooldownSeconds)
            history.lastSummary = "扩展在 \(Int(windowSeconds)) 秒内连续启动失败 \(history.abnormalExitTimestamps.count) 次，已熔断自动重连"
        }
        try? AtomicFileStore.encodeAndWriteAtomic(
            history,
            to: paths.sharedCrashHistoryURL,
            fileManager: fileManager
        )
        markExtensionCleanStop(stopReason: -1, lastFootprintBytes: lastFootprintBytes, pid: pid, now: now)
    }

    func markExtensionCleanStop(
        stopReason: Int,
        lastFootprintBytes: UInt64,
        pid: Int32 = ProcessInfo.processInfo.processIdentifier,
        now: Date = Date()
    ) {
        let existing = readExtensionSentinel()
        let nextCleanReason = stopReason >= 0 ? stopReason : existing?.effectiveCleanStopReason
        let nextCleanAt = stopReason >= 0 ? now : existing?.lastCleanStopAt
        let sentinel = ExtensionSentinel(
            pid: pid,
            startedAt: now,
            lastFootprintBytes: lastFootprintBytes,
            cleanShutdown: true,
            stopReason: stopReason,
            lastCleanStopReason: nextCleanReason,
            lastCleanStopAt: nextCleanAt,
            minAvailableMemoryBytes: existing?.minAvailableMemoryBytes,
            heldAtMinAvailableBytes: existing?.heldAtMinAvailableBytes
        )
        try? AtomicFileStore.encodeAndWriteAtomic(
            sentinel,
            to: paths.sharedSentinelURL,
            fileManager: fileManager
        )
        try? fileManager.removeItem(at: paths.sharedGoCrashLogURL)
    }

    func writeExtensionLogTail(_ entries: [TsubasaXLogEntry]) {
        let encoder = AtomicFileStore.makeDefaultEncoder()
        encoder.outputFormatting = [.sortedKeys]
        var buffer = Data()
        for entry in entries.suffix(200) {
            if let line = try? encoder.encode(entry) {
                buffer.append(line)
                buffer.append(0x0A)
            }
        }
        try? AtomicFileStore.writeAtomic(buffer, to: paths.sharedExtensionLogTailURL, fileManager: fileManager)
    }

    func clearExtensionLogTail() {
        try? fileManager.removeItem(at: paths.sharedExtensionLogTailURL)
    }

    func readExtensionLogTail() -> String {
        guard let data = try? Data(contentsOf: paths.sharedExtensionLogTailURL),
              let text = String(data: data, encoding: .utf8)
        else {
            return ""
        }
        return text
    }
}

private extension TunnelStateCoordinator {
    func buildAbnormalExitSummary(previous: ExtensionSentinel, goCrashSummary: String?) -> String {
        var details: [String] = [
            "末次采样内存 \(ByteRateFormatter.formatBytes(previous.lastFootprintBytes))",
        ]
        if let minAvailable = previous.minAvailableMemoryBytes {
            let minText = ByteRateFormatter.formatBytes(minAvailable)
            if let held = previous.heldAtMinAvailableBytes {
                details.append("最低剩余内存 \(minText)（当时占用 \(ByteRateFormatter.formatBytes(held))）")
            } else {
                details.append("最低剩余内存 \(minText)")
            }
        }
        var summary = "检测到代理服务上一次异常退出（疑似内存占用过高或意外中断，\(details.joined(separator: "，"))）"
        if let goCrashSummary, !goCrashSummary.isEmpty {
            summary += "；Go Crash 摘要：\(goCrashSummary)"
        }
        return summary
    }

    func consumeRedactedGoCrashSummary() -> String? {
        let crashURL = paths.sharedGoCrashLogURL
        guard fileManager.fileExists(atPath: crashURL.path) else {
            return nil
        }
        defer { try? fileManager.removeItem(at: crashURL) }
        guard let data = try? Data(contentsOf: crashURL), !data.isEmpty else {
            return nil
        }
        var end = min(data.count, 64 * 1024)
        while end > 0, end < data.count, (data[data.startIndex + end] & 0xC0) == 0x80 {
            end -= 1
        }
        guard let decoded = String(bytes: data.prefix(end), encoding: .utf8) else {
            return nil
        }
        let rawText = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawText.isEmpty else {
            return nil
        }
        let sanitized = DiagnosticBundleBuilder.sanitizePathAndSecrets(
            TsubasaXLogging.redactText(rawText)
        ).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !sanitized.isEmpty else {
            return nil
        }
        if sanitized.count <= Self.maxGoCrashSummaryCharacters {
            return sanitized
        }
        let keepCount = max(0, Self.maxGoCrashSummaryCharacters - 3)
        return String(sanitized.prefix(keepCount)) + "..."
    }
}
