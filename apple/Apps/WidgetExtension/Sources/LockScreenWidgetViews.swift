import SwiftUI
import TsubasaXShared
import WidgetKit

struct AccessoryCircularWidgetView: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        ZStack {
            AccessoryWidgetBackground()

            VStack(spacing: 2) {
                Image("TsubasaXMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 21, height: 21)
                    .widgetAccentable(snapshot.isConnected)

                Text(snapshot.isConnected ? "ON" : "OFF")
                    .font(.system(size: 10, weight: .bold, design: .rounded))
                    .monospacedDigit()
                    .foregroundStyle(snapshot.isConnected ? .primary : .secondary)
                    .widgetAccentable(snapshot.isConnected)
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("TsubasaX")
        .accessibilityValue(snapshot.controlCenterSubtitle)
    }
}

struct AccessoryRectangularWidgetView: View {
    let snapshot: WidgetSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 5) {
                Image("TsubasaXMark")
                    .resizable()
                    .scaledToFit()
                    .frame(width: 14, height: 14)
                    .widgetAccentable(true)

                Text(primaryTitle)
                    .font(.headline)
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
            }

            Text(snapshot.lockScreenSubtitle)
                .font(.caption)
                .foregroundStyle(.secondary)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(primaryTitle)
        .accessibilityValue(snapshot.lockScreenSubtitle)
    }

    private var primaryTitle: String {
        snapshot.isConnected ? snapshot.displayNodeName : "TsubasaX 已断开"
    }
}
