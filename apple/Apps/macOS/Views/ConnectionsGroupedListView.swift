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
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    let group: ProcessConnectionGroup
    let isExpanded: Bool
    let isStriped: Bool
    let onToggle: () -> Void
    let onDisconnectAll: () -> Void

    var body: some View {
        let totalTrafficText = "↓\(DesktopByteFormat.bytes(group.downloadTotal))  "
            + "↑\(DesktopByteFormat.bytes(group.uploadTotal))"
        let rateText = "↓\(DesktopByteFormat.rate(Double(group.downloadRate)))  "
            + "↑\(DesktopByteFormat.rate(Double(group.uploadRate)))"

        HStack(spacing: 10) {
            Button(action: onToggle) {
                HStack(spacing: 8) {
                    Image(systemName: "chevron.right")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                        .rotationEffect(.degrees(isExpanded ? 90 : 0))
                        .animation(reduceMotion ? nil : .easeOut(duration: 0.16), value: isExpanded)
                        .frame(width: 12)

                    Image(nsImage: ProcessIconCache.shared.icon(forProcessPath: group.processPath))
                        .resizable()
                        .interpolation(.high)
                        .frame(width: 20, height: 20)
                        .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(group.processName)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(MacPalette.primaryText(scheme))
                                .lineLimit(1)
                            Text(verbatim: "\(String(group.connectionCount)) 条")
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                                .foregroundStyle(MacPalette.secondaryText(scheme))
                                .padding(.horizontal, 5.5)
                                .padding(.vertical, 1)
                                .background(MacPalette.subtleFill(scheme), in: Capsule())
                        }
                        Text(verbatim: "\(group.primaryOutboundSummary) · \(group.primaryRuleSummary)")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    VStack(alignment: .trailing, spacing: 2) {
                        Text(verbatim: totalTrafficText)
                            .font(.system(size: 11, weight: .medium).monospacedDigit())
                            .foregroundStyle(MacPalette.primaryText(scheme))
                        if group.totalRate > 0 {
                            Text(verbatim: rateText)
                                .font(.system(size: 10).monospacedDigit())
                                .foregroundStyle(MacPalette.tertiaryText(scheme))
                        }
                    }
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            MacSmallButton(title: "断开", role: .destructive, action: onDisconnectAll)
                .help("断开「\(group.processName)」的全部活跃连接")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(
            isHovered
                ? MacPalette.subtleFill(scheme).opacity(0.65)
                : (isStriped ? MacPalette.zebraStripe(scheme) : .clear)
        )
        .onHover { isHovered = $0 }
    }
}

private struct GroupedChildConnectionRow: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let connection: DesktopActiveConnection
    let isSelected: Bool

    var body: some View {
        let targetText = ConnectionEndpointFormatter.displayTarget(for: connection)
        HStack(spacing: 8) {
            Rectangle()
                .fill(isSelected ? MacPalette.brand(scheme) : MacPalette.separator(scheme))
                .frame(width: 1.5, height: 14)
                .padding(.trailing, 4)

            Text(verbatim: targetText)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)

            if connection.metadata.network.lowercased() == "udp" {
                Text(verbatim: "UDP")
                    .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(
                        MacPalette.subtleFill(scheme),
                        in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                    )
                    .fixedSize()
            }

            Spacer(minLength: 8)

            HStack(spacing: 5) {
                Circle()
                    .fill(connection.isDirect ? MacPalette.tertiaryText(scheme) : MacPalette.brand(scheme))
                    .frame(width: 5, height: 5)
                Text(ConnectionChainText.label(for: connection))
                    .font(.system(size: 11))
                    .foregroundStyle(
                        connection.isDirect ? MacPalette.secondaryText(scheme) : MacPalette.primaryText(scheme)
                    )
                    .lineLimit(1)
            }

            Text(verbatim: DesktopByteFormat.bytes(connection.totalTraffic))
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .frame(width: 68, alignment: .trailing)
        }
        .padding(.leading, 36)
        .padding(.trailing, 14)
        .frame(height: 29)
        .background(rowFill)
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
    }

    private var rowFill: Color {
        if isSelected {
            return MacPalette.brand(scheme).opacity(scheme == .dark ? 0.20 : 0.12)
        }
        if isHovered {
            return MacPalette.subtleFill(scheme).opacity(0.65)
        }
        return MacPalette.insetFill(scheme).opacity(0.45)
    }
}
