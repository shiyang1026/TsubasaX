import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared
import UIKit

struct ObservabilityView: View {
    @Environment(AppState.self) private var appState
    @State private var searchText = ""
    @State private var logLevelFilter = "all"
    @State private var inspectingConnection: ConnectionItem?
    @State private var showDiagnosticSheet = false
    @State private var showCloseAllConfirmation = false
    @State private var showClearHistoryConfirmation = false

    var body: some View {
        @Bindable var state = appState

        NavigationStack {
            List {
                Section {
                    Picker("视图", selection: $state.observabilitySegment) {
                        ForEach(ObservabilitySegment.allCases) { seg in
                            Text(seg.rawValue).tag(seg)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                }

                if appState.isTunnelActive, appState.hasPendingConfigChanges {
                    Section {
                        TsubasaXActionBannerCard(
                            style: .info,
                            symbol: "arrow.clockwise",
                            title: "配置已更新",
                            detail: "重连后生效",
                            actionTitle: "重连",
                            action: { Task { await appState.reconnectToApplyChanges() } }
                        )
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
                    }
                }

                switch appState.observabilitySegment {
                case .connections:
                    ConnectionsListSection(
                        searchText: searchText,
                        onSelect: { inspectingConnection = $0 }
                    )
                case .dns:
                    DNSDiagnosticsSection(searchText: searchText)
                case .logs:
                    LogsListSection(searchText: searchText, logLevelFilter: $logLevelFilter)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("活动")
            .searchable(text: $searchText, prompt: searchPrompt)
            .task(id: appState.observabilitySegment) {
                await appState.refreshObservabilityNow()
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    ObservabilityToolbarControls(
                        onShowDiagnostics: { showDiagnosticSheet = true },
                        onRequestCloseAll: { showCloseAllConfirmation = true },
                        onRequestClearHistory: { showClearHistoryConfirmation = true }
                    )
                }
            }
            .refreshable {
                await appState.refreshObservabilityNow()
            }
            .sheet(item: $inspectingConnection) { conn in
                ConnectionDetailSheet(connection: conn)
                    .environment(appState)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showDiagnosticSheet) {
                DiagnosticExportSheet()
                    .environment(appState)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .confirmationDialog(
                "断开全部连接？",
                isPresented: $showCloseAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("全部断开", role: .destructive) {
                    Task { await appState.closeAllConnections() }
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog(
                "清除历史日志？",
                isPresented: $showClearHistoryConfirmation,
                titleVisibility: .visible
            ) {
                Button("清除历史日志", role: .destructive) {
                    Task { await appState.clearPersistedLogs() }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var searchPrompt: String {
        switch appState.observabilitySegment {
        case .connections:
            return "域名、IP、规则或出口"
        case .dns:
            return "过滤域名、解析结果、DNS 或规则"
        case .logs:
            return "日志关键词"
        }
    }
}

private struct ObservabilityToolbarControls: View {
    @Environment(AppState.self) private var appState
    let onShowDiagnostics: @MainActor () -> Void
    let onRequestCloseAll: @MainActor () -> Void
    let onRequestClearHistory: @MainActor () -> Void

    var body: some View {
        switch appState.observabilitySegment {
        case .connections, .dns:
            Menu {
                if appState.isTunnelActive {
                    Button("回收扩展内存", systemImage: "memorychip") {
                        Task { await appState.triggerMemoryReclaim() }
                    }
                    Button("重置底层连接", systemImage: "arrow.clockwise") {
                        Task { await appState.triggerNetworkReset() }
                    }
                    Divider()
                    Button("全部断开", systemImage: "xmark.circle", role: .destructive, action: onRequestCloseAll)
                        .disabled(appState.telemetry.connections.connections.isEmpty)
                }
                Button("导出诊断包", systemImage: "square.and.arrow.up", action: onShowDiagnostics)
            } label: {
                Image(systemName: "ellipsis.circle")
            }
            .accessibilityLabel("更多操作")
        case .logs:
            Menu {
                Button("清空当前屏幕", systemImage: "eraser") {
                    appState.clearVisibleLogs()
                }
                .disabled(appState.telemetry.logs.isEmpty)
                Button("清除历史日志", systemImage: "trash", role: .destructive, action: onRequestClearHistory)
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("清理日志")

            Button(action: onShowDiagnostics) {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("导出诊断包")
        }
    }
}

private enum IOSConnectionsDisplayMode: String, CaseIterable, Identifiable {
    case detail = "明细"
    case byApp = "按应用"

    var id: String {
        rawValue
    }
}

private struct ConnectionsListSection: View {
    @Environment(AppState.self) private var appState
    let searchText: String
    let onSelect: @MainActor (ConnectionItem) -> Void
    @State private var displayMode: IOSConnectionsDisplayMode = .detail

    var body: some View {
        let items = NodeQueryPlanner.filterConnections(
            appState.telemetry.connections.connections,
            searchText: searchText
        )
        let groups: [ProcessConnectionGroup] = displayMode == .byApp ? aggregateGroups(from: items) : []
        let lang = appState.config.settings.language
        Section {
            if appState.isTunnelActive, !items.isEmpty {
                Picker("连接视图", selection: $displayMode) {
                    Text(AppStrings.text(.connectionsDetail, language: lang)).tag(IOSConnectionsDisplayMode.detail)
                    Text(AppStrings.text(.connectionsByApp, language: lang)).tag(IOSConnectionsDisplayMode.byApp)
                }
                .pickerStyle(.segmented)
            }

            if !appState.isTunnelActive {
                ContentUnavailableView("未连接", systemImage: "network.slash")
            } else if items.isEmpty {
                ContentUnavailableView("暂无活跃连接", systemImage: "tray")
            } else if displayMode == .byApp {
                groupedRows(groups: groups, items: items)
            } else {
                detailRows(items: items)
            }
        } header: {
            if appState.isTunnelActive {
                HStack {
                    if displayMode == .byApp, !groups.isEmpty {
                        Text("按应用 · \(groups.count) 组 / \(items.count) 条")
                    } else {
                        Text("活跃连接 · \(items.count)")
                    }
                    Spacer()
                    Text(totalTrafficSummary)
                        .font(.caption2.monospacedDigit())
                }
            }
        }
    }

    private func detailRows(items: [ConnectionItem]) -> some View {
        ForEach(items) { conn in
            Button {
                onSelect(conn)
            } label: {
                SurgeConnectionRow(conn: conn)
            }
            .buttonStyle(.plain)
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("断开", role: .destructive) {
                    Task { await appState.closeConnection(id: conn.id) }
                }
            }
        }
    }

    @ViewBuilder
    private func groupedRows(groups: [ProcessConnectionGroup], items: [ConnectionItem]) -> some View {
        let itemsByID = Dictionary(
            items.map { ($0.id, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        ForEach(groups) { group in
            let children = group.connectionIDs.compactMap { itemsByID[$0] }
            DisclosureGroup {
                ForEach(children) { conn in
                    Button {
                        onSelect(conn)
                    } label: {
                        SurgeConnectionRow(conn: conn)
                    }
                    .buttonStyle(.plain)
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        Button("断开", role: .destructive) {
                            Task { await appState.closeConnection(id: conn.id) }
                        }
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    HStack {
                        Text(group.processName)
                            .font(.subheadline.weight(.medium))
                            .lineLimit(1)
                        Spacer()
                        Text("\(group.connectionCount) 条")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    let down = ByteRateFormatter.formatDecimalBytes(group.downloadTotal)
                    let up = ByteRateFormatter.formatDecimalBytes(group.uploadTotal)
                    Text("\(group.primaryOutboundSummary) · ↓\(down) ↑\(up)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                Button("断开全部", role: .destructive) {
                    Task {
                        await appState.closeConnections(
                            ids: group.connectionIDs,
                            processName: group.processName
                        )
                    }
                }
            }
        }
    }

    private func aggregateGroups(from items: [ConnectionItem]) -> [ProcessConnectionGroup] {
        let records = items.map { conn in
            ConnectionGroupRecord(
                id: conn.id,
                processName: conn.process,
                processPath: conn.processPath,
                target: conn.displayTarget,
                outbound: OutboundDisplayName.displayName(for: conn.primaryOutbound),
                rule: conn.rule,
                network: conn.network,
                upload: UInt64(max(0, conn.upload)),
                download: UInt64(max(0, conn.download)),
                isDirect: conn.isDirect
            )
        }
        return ConnectionGrouping.aggregate(records: records, sortBy: .totalTraffic, ascending: false)
    }

    private var totalTrafficSummary: String {
        let down = ByteRateFormatter.formatDecimalBytes(
            UInt64(max(0, appState.telemetry.connections.downloadTotal))
        )
        let up = ByteRateFormatter.formatDecimalBytes(
            UInt64(max(0, appState.telemetry.connections.uploadTotal))
        )
        return "↓\(down)  ↑\(up)"
    }
}

private struct SurgeConnectionRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let conn: ConnectionItem

    var body: some View {
        let outboundTint = colorForOutbound(conn.primaryOutbound)
        let down = ByteRateFormatter.formatDecimalBytes(UInt64(max(0, conn.download)))
        let up = ByteRateFormatter.formatDecimalBytes(UInt64(max(0, conn.upload)))

        HStack(spacing: 10) {
            TsubasaXIconBadge(symbolForOutbound(conn.primaryOutbound), tint: outboundTint, size: 28)

            VStack(alignment: .leading, spacing: 3) {
                Text("↓\(down)  ↑\(up)  ·  \(OutboundDisplayName.displayName(for: conn.primaryOutbound))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                Text(conn.displayTarget)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                HStack(spacing: 6) {
                    TsubasaXCapabilityBadge(
                        conn.network.uppercased(),
                        tint: conn.network.lowercased() == "udp"
                            ? TsubasaXPalette.uploadChart(for: colorScheme)
                            : TsubasaXPalette.downloadChart(for: colorScheme)
                    )
                    Text(conn.rule)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.tertiary)
                .accessibilityHidden(true)
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
    }

    private func symbolForOutbound(_ tag: String) -> String {
        switch tag {
        case TsubasaXConstants.outboundDirect:
            return "arrow.forward"
        case TsubasaXConstants.outboundBlock:
            return "hand.raised.fill"
        default:
            return "arrow.up.right"
        }
    }

    private func colorForOutbound(_ tag: String) -> Color {
        switch tag {
        case TsubasaXConstants.outboundDirect:
            return TsubasaXPalette.badgeGreen(for: colorScheme)
        case TsubasaXConstants.outboundBlock:
            return TsubasaXPalette.badgeRed(for: colorScheme)
        default:
            return TsubasaXPalette.badgeBlue(for: colorScheme)
        }
    }
}

private struct LogsListSection: View {
    @Environment(AppState.self) private var appState
    let searchText: String
    @Binding var logLevelFilter: String

    var body: some View {
        let items = NodeQueryPlanner.filterLogs(
            appState.telemetry.logs,
            levelFilter: logLevelFilter,
            searchText: searchText
        )
        Section {
            Picker("级别", selection: $logLevelFilter) {
                Text("全部").tag("all")
                Text("警告与错误").tag("warn")
                Text("仅错误").tag("error")
            }
            .pickerStyle(.segmented)

            if items.isEmpty {
                ContentUnavailableView("暂无日志", systemImage: "doc.text.magnifyingglass")
            } else {
                ForEach(items) { entry in
                    LogEntryRow(entry: entry)
                }
            }
        } header: {
            Text("日志 · \(items.count)")
        }
    }
}

private struct LogEntryRow: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let entry: TsubasaXLogEntry

    var body: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            HStack(spacing: 6) {
                TsubasaXCapabilityBadge(entry.level.uppercased(), tint: levelColor)
                Text(entry.event)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer()
                Text(entry.timestamp.formatted(date: .omitted, time: .standard))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Text(entry.message)
                .font(.caption.monospaced())
                .foregroundStyle(.primary)
                .textSelection(.enabled)
        }
        .padding(.vertical, 2)
        .contextMenu {
            Button("复制日志", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = "[\(entry.level.uppercased())] \(entry.event): \(entry.message)"
                appState.showToast("已复制日志", style: .success)
            }
        }
    }

    private var levelColor: Color {
        switch entry.level {
        case "error", "fatal":
            return TsubasaXPalette.danger(for: colorScheme)
        case "warn":
            return TsubasaXPalette.warning(for: colorScheme)
        default:
            return .secondary
        }
    }
}
