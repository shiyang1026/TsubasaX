import AppKit
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct ConnectionsGroupedListView: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    @Bindable var store: MacConnectionsStore
    let groups: [ProcessConnectionGroup]

    var body: some View {
        ScrollView {
            LazyVStack(spacing: 0) {
                ForEach(Array(groups.enumerated()), id: \.element.id) { index, group in
                    let isExpanded = store.expandedProcessIDs.contains(group.id)
                    ProcessGroupHeaderRow(
                        group: group,
                        isExpanded: isExpanded,
                        isStriped: !index.isMultiple(of: 2),
                        onToggle: { store.toggleGroupExpanded(group.id) },
                        onDisconnectAll: {
                            Task {
                                await appState.closeConnections(
                                    ids: group.connectionIDs,
                                    processName: group.processName
                                )
                            }
                        }
                    )
                    if isExpanded {
                        let children = store.connections(forGroup: group)
                        ForEach(children) { conn in
                            GroupedChildConnectionRow(
                                connection: conn,
                                isSelected: store.selectedConnectionID == conn.id
                            )
                            .onTapGesture {
                                store.selectedConnectionID = conn.id
                            }
                            .contextMenu {
                                ConnectionContextMenu(connection: conn, appState: appState)
                            }
                        }
                    }
                    Rectangle()
                        .fill(MacPalette.separator(scheme).opacity(0.6))
                        .frame(height: 0.5)
                        .padding(.leading, 14)
                }
            }
        }
    }
}

private struct ProcessGroupHeaderRow: View {
    @Environment(\.colorScheme) private var scheme
    let group: ProcessConnectionGroup
    let isExpanded: Bool
    let isStriped: Bool
    let onToggle: () -> Void
    let onDisconnectAll: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: isExpanded ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                        .frame(width: 12)
                    Image(nsImage: ProcessIconCache.shared.icon(forProcessPath: group.processPath))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 19, height: 19)
                        .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                    VStack(alignment: .leading, spacing: 1.5) {
                        HStack(spacing: 6) {
                            Text(group.processName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(MacPalette.primaryText(scheme))
                                .lineLimit(1)
                            Text("\(group.connectionCount) 条")
                                .font(.system(size: 10.5).monospacedDigit())
                                .foregroundStyle(MacPalette.tertiaryText(scheme))
                        }
                        Text("\(group.primaryOutboundSummary) · \(group.primaryRuleSummary)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
                    VStack(alignment: .trailing, spacing: 1.5) {
                        Text(
                            "↓\(DesktopByteFormat.bytes(group.downloadTotal))  "
                                + "↑\(DesktopByteFormat.bytes(group.uploadTotal))"
                        )
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        if group.totalRate > 0 {
                            Text(
                                "↓\(DesktopByteFormat.rate(Double(group.downloadRate)))  "
                                    + "↑\(DesktopByteFormat.rate(Double(group.uploadRate)))"
                            )
                            .font(.system(size: 10).monospacedDigit())
                            .foregroundStyle(MacPalette.tertiaryText(scheme))
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button("断开", action: onDisconnectAll)
                .buttonStyle(.bordered)
                .controlSize(.mini)
                .help("断开「\(group.processName)」的全部活跃连接")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 7)
        .background(isStriped ? MacPalette.zebraStripe(scheme) : .clear)
    }
}

private struct GroupedChildConnectionRow: View {
    @Environment(\.colorScheme) private var scheme
    let connection: DesktopActiveConnection
    let isSelected: Bool

    var body: some View {
        HStack(spacing: 8) {
            Text(connection.displayTarget)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
            if connection.metadata.network.lowercased() == "udp" {
                Text("UDP")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
            Spacer(minLength: 8)
            Text(ConnectionChainText.label(for: connection))
                .font(.system(size: 11))
                .foregroundStyle(
                    connection.isDirect ? MacPalette.secondaryText(scheme) : MacPalette.primaryText(scheme)
                )
                .lineLimit(1)
            Text(DesktopByteFormat.bytes(connection.totalTraffic))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .frame(width: 66, alignment: .trailing)
        }
        .padding(.leading, 46)
        .padding(.trailing, 14)
        .frame(height: 28)
        .background(
            isSelected
                ? MacPalette.brand(scheme).opacity(scheme == .dark ? 0.20 : 0.12)
                : MacPalette.insetFill(scheme).opacity(0.45)
        )
        .contentShape(Rectangle())
    }
}
