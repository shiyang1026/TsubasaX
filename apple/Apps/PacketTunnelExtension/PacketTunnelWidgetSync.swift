import Foundation
import TsubasaXShared
#if canImport(WidgetKit)
import WidgetKit
#endif

enum PacketTunnelWidgetSync {
    static func sync(
        store: AppGroupWidgetSnapshotStore,
        state: ConnectionLifecycleState,
        outboundMode: OutboundMode,
        selectedDefault: String
    ) {
        let existing = store.load()
        let isConnected = state == .connected || state == .degraded
        let resolvedNode = selectedDefault.isEmpty ? (existing?.selectedNode ?? "") : selectedDefault
        let snapshot = WidgetStatusSnapshot(
            state: state,
            outboundMode: outboundMode,
            selectedNode: resolvedNode,
            isMeshOnly: existing?.isMeshOnly ?? false,
            activeConnections: isConnected ? (existing?.activeConnections ?? 0) : 0,
            uploadRateBytesPerSec: isConnected ? (existing?.uploadRateBytesPerSec ?? 0) : 0,
            downloadRateBytesPerSec: isConnected ? (existing?.downloadRateBytesPerSec ?? 0) : 0,
            activeLatencyMs: isConnected ? existing?.activeLatencyMs : nil,
            meshOnlineCount: isConnected ? (existing?.meshOnlineCount ?? 0) : 0,
            meshTotalCount: existing?.meshTotalCount ?? 0,
            updatedAt: Date()
        )
        try? store.save(snapshot)
        guard existing?.displayFingerprint != snapshot.displayFingerprint else { return }
        #if canImport(WidgetKit)
        WidgetCenter.shared.reloadAllTimelines()
        if #available(iOS 18.0, *) {
            ControlCenter.shared.reloadAllControls()
        }
        #endif
    }

    static func memoryContext(from stats: MemoryStatsSnapshot) -> [String: String] {
        [
            "footprint": ByteRateFormatter.formatBytes(stats.processFootprint),
            "heap_alloc": ByteRateFormatter.formatBytes(stats.heapAlloc),
            "heap_inuse": ByteRateFormatter.formatBytes(stats.heapInuse),
            "heap_idle": ByteRateFormatter.formatBytes(stats.heapIdle),
            "heap_rel": ByteRateFormatter.formatBytes(stats.heapReleased),
            "avail": ByteRateFormatter.formatBytes(stats.availableMemory),
            "goroutines": "\(stats.numGoroutine)",
        ]
    }

    static func memoryAndStorageContext(
        from stats: MemoryStatsSnapshot,
        paths: TsubasaXContainerPaths
    ) -> [String: String] {
        var ctx = memoryContext(from: stats)
        let storage = ExtensionCacheMaintenance.storageFootprint(paths: paths)
        ctx.merge(storage.logContext()) { _, new in new }
        return ctx
    }

    static func formattedLogMessage(for entry: TsubasaXLogEntry) -> String {
        guard !entry.context.isEmpty else { return entry.message }
        let pairs = entry.context.keys.sorted().map { key in
            "\(key)=\(entry.context[key] ?? "")"
        }
        return "\(entry.message) [" + pairs.joined(separator: " ") + "]"
    }

    static func makeError(code: Int, message: String) -> NSError {
        NSError(
            domain: "io.github.shiyang1026.tsubasax.packet-tunnel",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
