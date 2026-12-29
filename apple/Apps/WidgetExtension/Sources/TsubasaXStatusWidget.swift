import SwiftUI
import TsubasaXShared
import WidgetKit

struct TsubasaXStatusWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(
            kind: TsubasaXWidgetKinds.status,
            provider: TsubasaXWidgetTimelineProvider()
        ) { entry in
            TsubasaXStatusWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("TsubasaX")
        .description("查看隧道连接状态，一键开关代理或切换出站模式。")
        .supportedFamilies([
            .systemSmall,
            .systemMedium,
            .accessoryCircular,
            .accessoryRectangular,
        ])
    }
}

struct TsubasaXStatusWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family

    let entry: TsubasaXWidgetEntry

    var body: some View {
        contentView
            .containerBackground(for: .widget) {
                WidgetContainerBackground(
                    isConnected: entry.snapshot.isConnected,
                    family: family
                )
            }
    }

    @ViewBuilder
    private var contentView: some View {
        switch family {
        case .systemSmall:
            SmallStatusWidgetView(snapshot: entry.snapshot)
        case .systemMedium:
            MediumStatusWidgetView(snapshot: entry.snapshot)
        case .accessoryCircular:
            AccessoryCircularWidgetView(snapshot: entry.snapshot)
        case .accessoryRectangular:
            AccessoryRectangularWidgetView(snapshot: entry.snapshot)
        default:
            SmallStatusWidgetView(snapshot: entry.snapshot)
        }
    }
}
