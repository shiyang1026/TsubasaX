import Foundation

public struct WidgetStatusSnapshot: Codable, Sendable, Equatable {
    public let state: ConnectionLifecycleState
    public let outboundMode: OutboundMode
    public let selectedNode: String
    public let isMeshOnly: Bool
    public let activeConnections: Int
    public let uploadRateBytesPerSec: UInt64
    public let downloadRateBytesPerSec: UInt64
    public let updatedAt: Date

    public init(
        state: ConnectionLifecycleState = .disconnected,
        outboundMode: OutboundMode = .rule,
        selectedNode: String = "",
        isMeshOnly: Bool = false,
        activeConnections: Int = 0,
        uploadRateBytesPerSec: UInt64 = 0,
        downloadRateBytesPerSec: UInt64 = 0,
        updatedAt: Date = Date()
    ) {
        self.state = state
        self.outboundMode = outboundMode
        self.selectedNode = selectedNode
        self.isMeshOnly = isMeshOnly
        self.activeConnections = activeConnections
        self.uploadRateBytesPerSec = uploadRateBytesPerSec
        self.downloadRateBytesPerSec = downloadRateBytesPerSec
        self.updatedAt = updatedAt
    }

    public var isConnected: Bool {
        state == .connected || state == .degraded
    }

    public var displaySubtitle: String {
        if isMeshOnly {
            return "私有设备组网"
        }
        let trimmed = selectedNode.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? outboundMode.clashModeName : trimmed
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
