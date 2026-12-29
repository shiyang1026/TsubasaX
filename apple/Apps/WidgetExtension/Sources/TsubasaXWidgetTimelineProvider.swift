import Foundation
import TsubasaXShared
import WidgetKit

struct TsubasaXWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: WidgetSnapshot
    let isPlaceholder: Bool
}

struct TsubasaXWidgetTimelineProvider: TimelineProvider {
    static let galleryPreviewSnapshot = WidgetSnapshot(
        state: .connected,
        outboundMode: .rule,
        selectedNode: "东京 01",
        isMeshOnly: false,
        activeConnections: 6,
        uploadRateBytesPerSec: 0,
        downloadRateBytesPerSec: 0,
        activeLatencyMs: 42,
        meshOnlineCount: 2,
        meshTotalCount: 3,
        updatedAt: Date()
    )

    func placeholder(in _: Context) -> TsubasaXWidgetEntry {
        TsubasaXWidgetEntry(
            date: Date(),
            snapshot: Self.galleryPreviewSnapshot,
            isPlaceholder: true
        )
    }

    func getSnapshot(in context: Context, completion: @escaping (TsubasaXWidgetEntry) -> Void) {
        let loaded = WidgetSnapshot.loadFromAppGroup()
        let snapshot = (context.isPreview && loaded.updatedAt == .distantPast)
            ? Self.galleryPreviewSnapshot
            : loaded
        completion(
            TsubasaXWidgetEntry(
                date: Date(),
                snapshot: snapshot,
                isPlaceholder: false
            )
        )
    }

    func getTimeline(in _: Context, completion: @escaping (Timeline<TsubasaXWidgetEntry>) -> Void) {
        let now = Date()
        let snapshot = WidgetSnapshot.loadFromAppGroup()
        let entry = TsubasaXWidgetEntry(
            date: now,
            snapshot: snapshot,
            isPlaceholder: false
        )
        let nextRefresh = Calendar.current.date(byAdding: .minute, value: 15, to: now)
            ?? now.addingTimeInterval(900)
        completion(Timeline(entries: [entry], policy: .after(nextRefresh)))
    }
}
