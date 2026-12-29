import AppIntents
import SwiftUI
import TsubasaXShared
import WidgetKit

@available(iOS 18.0, *)
struct TunnelControlValueProvider: ControlValueProvider {
    var previewValue: WidgetSnapshot {
        WidgetSnapshot(
            state: .connected,
            outboundMode: .rule,
            selectedNode: "东京 01",
            activeLatencyMs: 42
        )
    }

    func currentValue() async throws -> WidgetSnapshot {
        WidgetSnapshot.loadFromAppGroup()
    }
}

@available(iOS 18.0, *)
struct TsubasaXTunnelControlWidget: ControlWidget {
    var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(
            kind: TsubasaXWidgetKinds.tunnelControl,
            provider: TunnelControlValueProvider()
        ) { snapshot in
            ControlWidgetToggle(
                "TsubasaX",
                isOn: snapshot.isConnected,
                action: SetTunnelConnectedIntent()
            ) { isOn in
                Label(
                    isOn ? "已连接 · \(snapshot.shortModeLabel)" : "已断开",
                    image: "TsubasaXMark"
                )
            }
            .tint(WidgetPalette.controlCenterEmerald)
        }
        .displayName("TsubasaX")
        .description("快速开启或关闭 TsubasaX 隧道连接。")
    }
}
