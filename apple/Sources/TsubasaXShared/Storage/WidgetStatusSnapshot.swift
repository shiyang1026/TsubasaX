import Foundation

public typealias WidgetSnapshot = WidgetStatusSnapshot

public struct WidgetDisplayFingerprint: Sendable, Equatable {
    public let state: ConnectionLifecycleState
    public let outboundMode: OutboundMode
    public let selectedNode: String
    public let isMeshOnly: Bool
    public let meshOnlineCount: Int
    public let meshTotalCount: Int
    public let hasLatency: Bool

    public init(
        state: ConnectionLifecycleState,
        outboundMode: OutboundMode,
        selectedNode: String,
        isMeshOnly: Bool,
        meshOnlineCount: Int,
        meshTotalCount: Int,
        hasLatency: Bool
    ) {
        self.state = state
        self.outboundMode = outboundMode
        self.selectedNode = selectedNode
        self.isMeshOnly = isMeshOnly
        self.meshOnlineCount = meshOnlineCount
        self.meshTotalCount = meshTotalCount
        self.hasLatency = hasLatency
    }
}

public struct WidgetStatusSnapshot: Codable, Sendable, Equatable {
    public let state: ConnectionLifecycleState
    public let outboundMode: OutboundMode
    public let selectedNode: String
    public let isMeshOnly: Bool
    public let activeConnections: Int
    public let uploadRateBytesPerSec: UInt64
    public let downloadRateBytesPerSec: UInt64
    public let activeLatencyMs: Int?
    public let meshOnlineCount: Int
    public let meshTotalCount: Int
    public let updatedAt: Date

    public init(
        state: ConnectionLifecycleState = .disconnected,
        outboundMode: OutboundMode = .rule,
        selectedNode: String = "",
        isMeshOnly: Bool = false,
        activeConnections: Int = 0,
        uploadRateBytesPerSec: UInt64 = 0,
        downloadRateBytesPerSec: UInt64 = 0,
        activeLatencyMs: Int? = nil,
        meshOnlineCount: Int = 0,
        meshTotalCount: Int = 0,
        updatedAt: Date = Date()
    ) {
        self.state = state
        self.outboundMode = outboundMode
        self.selectedNode = selectedNode
        self.isMeshOnly = isMeshOnly
        self.activeConnections = activeConnections
        self.uploadRateBytesPerSec = uploadRateBytesPerSec
        self.downloadRateBytesPerSec = downloadRateBytesPerSec
        self.activeLatencyMs = activeLatencyMs
        self.meshOnlineCount = max(0, meshOnlineCount)
        self.meshTotalCount = max(0, meshTotalCount)
        self.updatedAt = updatedAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        state = try c.decodeIfPresent(ConnectionLifecycleState.self, forKey: .state) ?? .disconnected
        outboundMode = try c.decodeIfPresent(OutboundMode.self, forKey: .outboundMode) ?? .rule
        selectedNode = try c.decodeIfPresent(String.self, forKey: .selectedNode) ?? ""
        isMeshOnly = try c.decodeIfPresent(Bool.self, forKey: .isMeshOnly) ?? false
        activeConnections = try c.decodeIfPresent(Int.self, forKey: .activeConnections) ?? 0
        uploadRateBytesPerSec = try c.decodeIfPresent(UInt64.self, forKey: .uploadRateBytesPerSec) ?? 0
        downloadRateBytesPerSec = try c.decodeIfPresent(UInt64.self, forKey: .downloadRateBytesPerSec) ?? 0
        activeLatencyMs = try c.decodeIfPresent(Int.self, forKey: .activeLatencyMs)
        meshOnlineCount = try max(0, c.decodeIfPresent(Int.self, forKey: .meshOnlineCount) ?? 0)
        meshTotalCount = try max(0, c.decodeIfPresent(Int.self, forKey: .meshTotalCount) ?? 0)
        updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
    }

    public static var placeholder: WidgetStatusSnapshot {
        WidgetStatusSnapshot(
            state: .disconnected,
            outboundMode: .rule,
            selectedNode: "",
            isMeshOnly: false,
            activeConnections: 0,
            uploadRateBytesPerSec: 0,
            downloadRateBytesPerSec: 0,
            activeLatencyMs: nil,
            meshOnlineCount: 0,
            meshTotalCount: 0,
            updatedAt: .distantPast
        )
    }

    public static func loadFromAppGroup(
        paths: TsubasaXContainerPaths = .resolve()
    ) -> WidgetStatusSnapshot {
        AppGroupWidgetSnapshotStore(paths: paths).load() ?? .placeholder
    }

    public var isConnected: Bool {
        state == .connected || state == .degraded
    }

    public var displayNodeName: String {
        if isMeshOnly {
            return "私有设备组网"
        }
        let logical = OutboundDisplayName.logicalTag(for: selectedNode)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return logical.isEmpty ? "TsubasaX" : logical
    }

    public var shortModeLabel: String {
        switch outboundMode {
        case .rule: return "规则"
        case .global: return "全局"
        case .direct: return "直连"
        }
    }

    public var controlCenterSubtitle: String {
        isConnected ? "已连接 · \(shortModeLabel)" : "已断开"
    }

    public var meshSummaryText: String? {
        guard meshTotalCount > 0 else { return nil }
        return "组网 \(meshOnlineCount)/\(meshTotalCount) 在线"
    }

    public var displaySubtitle: String {
        if isMeshOnly {
            return "私有设备组网"
        }
        let trimmed = selectedNode.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? outboundMode.clashModeName : trimmed
    }

    public var displayFingerprint: WidgetDisplayFingerprint {
        WidgetDisplayFingerprint(
            state: state,
            outboundMode: outboundMode,
            selectedNode: selectedNode,
            isMeshOnly: isMeshOnly,
            meshOnlineCount: meshOnlineCount,
            meshTotalCount: meshTotalCount,
            hasLatency: activeLatencyMs != nil
        )
    }
}

public enum WidgetReloadDecision {
    public static let latencyReloadCooldownSeconds: TimeInterval = 60
    public static let significantLatencyDeltaMs = 15

    public static func shouldReloadTimelines(
        previous: WidgetStatusSnapshot?,
        current: WidgetStatusSnapshot,
        lastReloadAt: Date?,
        now: Date = Date(),
        force: Bool = false
    ) -> Bool {
        if force {
            return true
        }
        guard let previous else {
            return true
        }
        if previous.displayFingerprint != current.displayFingerprint {
            return true
        }
        if let prevLatency = previous.activeLatencyMs,
           let currLatency = current.activeLatencyMs,
           abs(currLatency - prevLatency) >= significantLatencyDeltaMs
        {
            let elapsed = lastReloadAt.map { now.timeIntervalSince($0) } ?? .infinity
            return elapsed >= latencyReloadCooldownSeconds
        }
        return false
    }
}

public struct AppGroupWidgetSnapshotStore: Sendable {
    private static let logger = TsubasaXLogging.logger(category: "WidgetSnapshot")
    public let fileURL: URL

    public init(fileURL: URL) {
        self.fileURL = fileURL
    }

    public init(paths: TsubasaXContainerPaths = .resolve()) {
        fileURL = paths.sharedWidgetSnapshotURL
    }

    public func save(_ snapshot: WidgetStatusSnapshot) throws {
        let data = try AtomicFileStore.makeDefaultEncoder().encode(snapshot)
        try AtomicFileStore.writeAtomic(data, to: fileURL)
    }

    public func load() -> WidgetStatusSnapshot? {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return nil }
        do {
            let data = try Data(contentsOf: fileURL)
            return try AtomicFileStore.makeDefaultDecoder().decode(WidgetStatusSnapshot.self, from: data)
        } catch {
            let safeErr = TsubasaXLogging.redactText(error.localizedDescription)
            Self.logger.warning("event=widget_snapshot_load_failed err=\(safeErr, privacy: .public)")
            return nil
        }
    }
}
