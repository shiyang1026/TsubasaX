import AppKit
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

private enum ConnectionSortColumn: Equatable {
    case process
    case target
    case outbound
    case download

    func comparator(ascending: Bool) -> KeyPathComparator<DesktopActiveConnection> {
        let order: SortOrder = ascending ? .forward : .reverse
        switch self {
        case .process: return KeyPathComparator(\.displayProcess, order: order)
        case .target: return KeyPathComparator(\.displayTarget, order: order)
        case .outbound: return KeyPathComparator(\.primaryOutbound, order: order)
        case .download: return KeyPathComparator(\.download, order: order)
        }
    }
}

private enum ConnectionColumns {
    static let app: CGFloat = 96
    static let outbound: CGFloat = 128
    static let download: CGFloat = 72
}

struct ConnectionsView: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    @Bindable var store: MacConnectionsStore
    @State private var sortColumn: ConnectionSortColumn = .download
    @State private var sortAscending = false
    @FocusState private var isSearchFocused: Bool
    @FocusState private var isTableFocused: Bool

    var body: some View {
        MacPageScaffold(title: MacNavigationTab.connections.title) {
            toolbar
        } content: {
            HStack(spacing: 0) {
                tablePanel
                if store.isInspectorPresented {
                    Rectangle()
                        .fill(MacPalette.separator(scheme))
                        .frame(width: 0.5)
                    ConnectionInspectorPanel(
                        connection: store.selectedConnection,
                        appState: appState
                    )
                    .frame(width: 268)
                    .background(MacPalette.windowBackground(scheme))
                    .transition(.move(edge: .trailing).combined(with: .opacity))
                }
            }
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(MacPalette.separator(scheme), lineWidth: 0.75)
            )
            .padding(.horizontal, MacLayout.pageHorizontalPadding)
            .padding(.bottom, MacLayout.pageBottomPadding)
            .animation(MacMotion.sidebar, value: store.isInspectorPresented)
        }
        .background {
            Button("") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        }
        .onAppear { store.sortOrder = [sortColumn.comparator(ascending: sortAscending)] }
    }

    private var toolbar: some View {
        let lang = appState.config.settings.language
        return HStack(spacing: 10) {
            MacGlassSegmented(
                options: ConnectionsViewMode.allCases,
                selection: store.viewMode,
                metrics: .compact,
                title: { $0.title(language: lang) },
                onSelect: { store.viewMode = $0 }
            )
            MacGlassSegmented(
                options: ConnectionsFilterScope.allCases,
                selection: store.filterScope,
                metrics: .compact,
                title: \.title,
                onSelect: { store.filterScope = $0 }
            )
            MacSearchPill(
                prompt: "搜索域名、进程或规则",
                text: $store.searchText,
                width: 176,
                showsShortcutHint: true,
                focus: $isSearchFocused
            )
            MacGlassIconGroup(height: 28) {
                MacGlassIconButton(systemImage: "xmark.circle", help: "断开全部活跃连接 (⌘⇧X)", fontSize: 12.5) {
                    Task { await appState.closeAllConnections() }
                }
                .keyboardShortcut("x", modifiers: [.command, .shift])
                .disabled(!appState.isActive || store.connections.isEmpty)
                MacGlassIconButton(
                    systemImage: "sidebar.right",
                    help: "切换连接详情检查器",
                    fontSize: 12.5,
                    isHighlighted: store.isInspectorPresented
                ) {
                    store.isInspectorPresented.toggle()
                }
            }
        }
    }

    private var tablePanel: some View {
        let isByApp = store.viewMode == .byApp
        let detailRows = isByApp ? [] : store.displayedConnections
        let groups = isByApp ? store.displayedProcessGroups : []
        let activeCount = isByApp ? store.filteredConnections.count : detailRows.count
        return VStack(spacing: 0) {
            if isByApp {
                groupedHeader
            } else {
                header
            }
            Rectangle().fill(MacPalette.separator(scheme)).frame(height: 0.5)
            if !appState.isActive {
                MacEmptyStateView(
                    symbol: "point.3.connected.trianglepath.dotted",
                    title: "代理未运行",
                    detail: "启动代理后可实时查看每个进程的活跃连接与路由决策路径"
                )
            } else if activeCount == 0 {
                MacEmptyStateView(
                    symbol: "point.3.connected.trianglepath.dotted",
                    title: "暂无活跃连接",
                    detail: store.searchText.isEmpty ? "当前没有正在传输的网络会话" : "没有匹配当前筛选条件的连接"
                )
            } else if isByApp {
                ConnectionsGroupedListView(appState: appState, store: store, groups: groups)
                    .onHover { store.setHoverFrozen($0) }
            } else {
                rowsList(detailRows)
                    .onHover { store.setHoverFrozen($0) }
            }
            Rectangle().fill(MacPalette.separator(scheme).opacity(0.75)).frame(height: 0.5)
            footer(count: activeCount, groupCount: groups.count)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MacPalette.cardSurface(scheme))
    }

    private var header: some View {
        let lang = appState.config.settings.language
        return HStack(spacing: 8) {
            headerCell("应用", column: .process, width: ConnectionColumns.app, alignment: .leading)
            headerCell("目标", column: .target, width: nil, alignment: .leading)
            if store.isHoverFrozen {
                hoverPausedBadge(language: lang)
            }
            headerCell("出口", column: .outbound, width: ConnectionColumns.outbound, alignment: .leading)
            headerCell("下载", column: .download, width: ConnectionColumns.download, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
    }

    private var groupedHeader: some View {
        let lang = appState.config.settings.language
        return HStack(spacing: 8) {
            Text("应用与连接汇总")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            Spacer()
            if store.isHoverFrozen {
                hoverPausedBadge(language: lang)
            }
            Text("实时速率 / 累计流量")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MacPalette.secondaryText(scheme))
        }
        .padding(.horizontal, 14)
        .frame(height: 32)
    }

    private func hoverPausedBadge(language: AppLanguage) -> some View {
        HStack(spacing: 3.5) {
            Image(systemName: "pause.circle.fill")
                .font(.system(size: 9.5))
            Text(AppStrings.text(.connectionsHoverPaused, language: language))
                .font(.system(size: 10, weight: .semibold))
        }
        .foregroundStyle(MacPalette.warning(scheme))
        .padding(.horizontal, 6.5)
        .padding(.vertical, 2)
        .background(MacPalette.warning(scheme).opacity(scheme == .dark ? 0.18 : 0.11), in: Capsule())
    }

    private func headerCell(
        _ title: String,
        column: ConnectionSortColumn,
        width: CGFloat?,
        alignment: Alignment
    ) -> some View {
        let isActive = sortColumn == column
        return Button {
            if isActive {
                sortAscending.toggle()
            } else {
                sortColumn = column
                sortAscending = column != .download
            }
            store.sortOrder = [sortColumn.comparator(ascending: sortAscending)]
        } label: {
            HStack(spacing: 3) {
                Text(title)
                if isActive {
                    Image(systemName: sortAscending ? "chevron.up" : "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(MacPalette.brand(scheme))
                }
            }
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(isActive ? MacPalette.primaryText(scheme) : MacPalette.secondaryText(scheme))
            .frame(maxWidth: width == nil ? .infinity : width, alignment: alignment)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .frame(width: width, alignment: alignment)
        .accessibilityLabel("按\(title)排序")
    }

    private func rowsList(_ rows: [DesktopActiveConnection]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(spacing: 0) {
                    ForEach(Array(rows.enumerated()), id: \.element.id) { index, conn in
                        ConnectionRowView(
                            connection: conn,
                            isSelected: store.selectedConnectionID == conn.id,
                            isStriped: !index.isMultiple(of: 2)
                        )
                        .id(conn.id)
                        .onTapGesture {
                            store.selectedConnectionID = conn.id
                            isTableFocused = true
                        }
                        .contextMenu { ConnectionContextMenu(connection: conn, appState: appState) }
                    }
                }
            }
            .focusable()
            .focused($isTableFocused)
            .focusEffectDisabled()
            .onKeyPress(.downArrow) { moveSelection(by: 1, rows: rows, proxy: proxy) }
            .onKeyPress(.upArrow) { moveSelection(by: -1, rows: rows, proxy: proxy) }
        }
    }

    private func moveSelection(by delta: Int, rows: [DesktopActiveConnection], proxy: ScrollViewProxy) -> KeyPress
        .Result
    {
        guard !rows.isEmpty else { return .ignored }
        let current = rows.firstIndex(where: { $0.id == store.selectedConnectionID }) ?? (delta > 0 ? -1 : rows.count)
        let next = min(max(current + delta, 0), rows.count - 1)
        store.selectedConnectionID = rows[next].id
        proxy.scrollTo(rows[next].id)
        return .handled
    }

    private func footer(count: Int, groupCount: Int) -> some View {
        let countSummary = store.viewMode == .byApp
            ? "\(String(groupCount)) 个应用 · \(String(count)) 个活跃连接"
            : "\(String(count)) 个活跃连接"
        let totals = "累计 ↓\(DesktopByteFormat.bytes(store.downloadTotal))  "
            + "↑\(DesktopByteFormat.bytes(store.uploadTotal))"
        return HStack {
            Text(verbatim: countSummary)
            Spacer()
            Text(verbatim: totals)
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(MacPalette.tertiaryText(scheme))
        .padding(.horizontal, 14)
        .frame(height: 30)
    }
}

private struct ConnectionRowView: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let connection: DesktopActiveConnection
    let isSelected: Bool
    let isStriped: Bool

    var body: some View {
        let targetText = ConnectionEndpointFormatter.displayTarget(for: connection)
        HStack(spacing: 8) {
            HStack(spacing: 7) {
                Image(nsImage: ProcessIconCache.shared.icon(forProcessPath: connection.metadata.sanitizedProcessPath))
                    .resizable()
                    .interpolation(.high)
                    .frame(width: 19, height: 19)
                    .clipShape(RoundedRectangle(cornerRadius: 4.5, style: .continuous))
                Text(connection.displayProcess)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .lineLimit(1)
            }
            .frame(width: ConnectionColumns.app, alignment: .leading)

            HStack(spacing: 6) {
                Text(verbatim: targetText)
                    .font(.system(size: 12, design: .monospaced))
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
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 5) {
                Circle()
                    .fill(connection.isDirect ? MacPalette.tertiaryText(scheme) : MacPalette.brand(scheme))
                    .frame(width: 5.5, height: 5.5)
                Text(ConnectionChainText.label(for: connection))
                    .font(.system(size: 11.5))
                    .foregroundStyle(
                        connection.isDirect ? MacPalette.secondaryText(scheme) : MacPalette.primaryText(scheme)
                    )
                    .lineLimit(1)
            }
            .frame(width: ConnectionColumns.outbound, alignment: .leading)

            Text(verbatim: DesktopByteFormat.bytes(connection.download))
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
                .frame(width: ConnectionColumns.download, alignment: .trailing)
        }
        .padding(.horizontal, 14)
        .frame(height: 34)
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
        return isStriped ? MacPalette.zebraStripe(scheme) : .clear
    }
}

enum ConnectionEndpointFormatter {
    static func displayTarget(for connection: DesktopActiveConnection) -> String {
        let host = connection.displayHostOnly
        let port = MacPortDisplay.formatPort(connection.metadata.destinationPort)
        guard !port.isEmpty else { return host }
        return MacPortDisplay.formatEndpoint(host: host, port: port)
    }
}

enum ConnectionChainText {
    static func label(for connection: DesktopActiveConnection) -> String {
        if connection.isDirect {
            return connection.chains.last.map(MacOutboundNaming.display) ?? "直连"
        }
        guard connection.chains.count >= 2 else { return connection.primaryOutbound }
        return connection.chains.prefix(2).reversed().joined(separator: " › ")
    }
}

struct ConnectionContextMenu: View {
    let connection: DesktopActiveConnection
    let appState: MacAppState

    var body: some View {
        let target = ConnectionRuleTarget.forHost(of: connection)
        let formattedTarget = ConnectionEndpointFormatter.displayTarget(for: connection)
        if let target {
            Button("为「\(target.displayLabel)」创建代理规则") {
                addRule(kind: target.kind, pattern: target.pattern, outbound: TsubasaXConstants.groupDefault)
            }
            Button("为「\(target.displayLabel)」创建直连规则") {
                addRule(kind: target.kind, pattern: target.pattern, outbound: TsubasaXConstants.outboundDirect)
            }
        }
        if connection.displayProcess != "—" {
            Button("为进程「\(connection.displayProcess)」创建代理规则") {
                addRule(
                    kind: .processName,
                    pattern: connection.displayProcess,
                    outbound: TsubasaXConstants.groupDefault
                )
            }
        }
        Divider()
        Button("复制目标主机") {
            appState.copyText(formattedTarget, toastMessage: "已复制目标主机")
        }
        Button("断开此连接", role: .destructive) {
            Task { await appState.closeConnection(id: connection.id) }
        }
    }

    private func addRule(kind: RuleMatcherKind, pattern: String, outbound: String) {
        Task { await appState.addUserRule(UserRule(kind: kind, pattern: pattern, outbound: outbound)) }
    }
}

struct ConnectionRuleTarget {
    let kind: RuleMatcherKind
    let pattern: String
    let displayLabel: String
    let proxyActionTitle: String
    let directActionTitle: String

    static func forHost(of connection: DesktopActiveConnection) -> ConnectionRuleTarget? {
        let domain = connection.metadata.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !domain.isEmpty {
            return ConnectionRuleTarget(
                kind: .domain,
                pattern: domain,
                displayLabel: domain,
                proxyActionTitle: "域名走代理",
                directActionTitle: "域名走直连"
            )
        }
        let ip = connection.metadata.destinationIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return nil }
        let cidr = ip.contains("/") ? ip : (ip.contains(":") ? "\(ip)/128" : "\(ip)/32")
        return ConnectionRuleTarget(
            kind: .ipCIDR,
            pattern: cidr,
            displayLabel: ip,
            proxyActionTitle: "IP 走代理",
            directActionTitle: "IP 走直连"
        )
    }
}
