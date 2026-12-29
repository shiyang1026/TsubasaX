import SwiftUI
import WidgetKit

enum TsubasaXWidgetKinds {
    static let status = "io.github.shiyang1026.tsubasax.widget.status"
    static let tunnelControl = "io.github.shiyang1026.tsubasax.control.tunnel"
}

@main
struct TsubasaXWidgetsBundle: WidgetBundle {
    var body: some Widget {
        TsubasaXStatusWidget()
        if #available(iOS 18.0, *) {
            TsubasaXTunnelControlWidget()
        }
    }
}
