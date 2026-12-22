import OroDesignSystem
import OroShared
import SwiftUI
import UIKit

struct ObservabilityTabView: View {
    @Environment(AppState.self) private var appState

    @State private var searchText = ""
    @State private var logLevelFilter = "all"

    var body: some View {
        @Bindable var state = appState

        NavigationStack {
            List {
                Section {
                    Picker("观测视图", selection: $state.observabilitySegment) {
                        ForEach(ObservabilitySegment.allCases) { seg in
                            Text(seg.rawValue).tag(seg)
                        }
                    }
                    .pickerStyle(.segmented)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    .sensoryFeedback(.selection, trigger: appState.observabilitySegment)

                    OroNoticeBanner(
                        style: .info,
                        title: "系统沙盒能力边界",
                        message: "受 iOS 系统沙盒限制，不支持规则级按 App 分流；活跃连接按目标域名与 IP 呈现。"
                    )
                }

                if appState.observabilitySegment == .connections {
                    ConnectionsListSection(searchText: searchText)
                } else {
                    LogsListSection(searchText: searchText, logLevelFilter: $logLevelFilter)
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("观测")
            .searchable(text: $searchText, prompt: searchPrompt)
            .task(id: appState.observabilitySegment) {
                await appState.refreshObservabilityNow()
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    ObservabilityToolbarControls()
                }
            }
            .refreshable {
                await appState.refreshObservabilityNow()
            }
        }
    }

    private var searchPrompt: String {
        appState.observabilitySegment == .connections ? "搜索域名、IP、规则或出口" : "搜索日志关键词或事件"
    }
}

private struct ObservabilityToolbarControls: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        if appState.observabilitySegment == .connections {
            Button("全部断开", role: .destructive) {
                Task { await appState.closeAllConnections() }
            }
            .disabled(!appState.isTunnelActive || appState.connections.connections.isEmpty)
        } else {
            Button {
                appState.clearVisibleLogs()
            } label: {
                Image(systemName: "trash")
            }
            .disabled(appState.logs.isEmpty)
            .accessibilityLabel("清空当前日志")

            if let url = appState.exportedDiagnosticURL {
                ShareLink(item: url) {
                    Image(systemName: "square.and.arrow.up")
                }
                .accessibilityLabel("分享诊断包")

                Button {
                    Task { await appState.exportDiagnosticBundleAsync() }
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .disabled(appState.isExportingDiagnostic)
                .accessibilityLabel("重新生成诊断包")
            } else {
                Button {
                    Task { await appState.exportDiagnosticBundleAsync() }
                } label: {
                    if appState.isExportingDiagnostic {
                        ProgressView()
                    } else {
                        Image(systemName: "doc.zipper")
                    }
                }
                .disabled(appState.isExportingDiagnostic)
                .accessibilityLabel("导出脱敏诊断包")
            }
        }
    }
}

private struct ConnectionsListSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let searchText: String

    var body: some View {
        let items = filteredConnections
        Section {
            if !appState.isTunnelActive {
                ContentUnavailableView(
                    "隧道未连接",
                    systemImage: "network.slash",
                    description: Text("开启代理连接后展示实时活跃连接表")
                )
            } else if items.isEmpty {
                ContentUnavailableView(
                    "暂无匹配的活跃连接",
                    systemImage: "tray",
                    description: Text("产生网络请求后将在此实时显示")
                )
            } else {
                summaryRow
                ForEach(items) { conn in
                    ConnectionItemRow(conn: conn, accentTint: OroPalette.uploadChart(for: colorScheme))
                        .swipeActions(edge: .trailing) {
                            Button("断开", role: .destructive) {
                                Task { await appState.closeConnection(id: conn.id) }
                            }
                        }
                }
            }
        } header: {
            Text("活跃连接（\(items.count)）")
        }
    }

    private var summaryRow: some View {
        HStack {
            Text("总计 \(appState.connections.totalCount) 条")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if appState.connections.truncated {
                OroCapabilityBadge("已截断")
            }
            Spacer()
            Text(
                "↑\(ByteRateFormatter.formatBytes(UInt64(max(0, appState.connections.uploadTotal)))) "
                    + "↓\(ByteRateFormatter.formatBytes(UInt64(max(0, appState.connections.downloadTotal))))"
            )
            .font(.caption.monospacedDigit().weight(.medium))
            .foregroundStyle(.secondary)
            .contentTransition(.numericText())
        }
    }

    private var filteredConnections: [ConnectionItem] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return appState.connections.connections }
        return appState.connections.connections.filter { conn in
            conn.displayTarget.localizedCaseInsensitiveContains(needle)
                || conn.rule.localizedCaseInsensitiveContains(needle)
                || conn.primaryOutbound.localizedCaseInsensitiveContains(needle)
        }
    }
}

private struct ConnectionItemRow: View {
    let conn: ConnectionItem
    let accentTint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text(conn.displayTarget)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: 4)
                OroCapabilityBadge(conn.network.uppercased(), tint: accentTint)
            }
            HStack {
                Text("\(conn.rule) -> \(conn.primaryOutbound)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(
                    "↑\(ByteRateFormatter.formatBytes(UInt64(max(0, conn.upload)))) "
                        + "↓\(ByteRateFormatter.formatBytes(UInt64(max(0, conn.download))))"
                )
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}

private struct LogsListSection: View {
    @Environment(AppState.self) private var appState
    let searchText: String
    @Binding var logLevelFilter: String

    var body: some View {
        let items = filteredLogs
        Section {
            Picker("日志级别", selection: $logLevelFilter) {
                Text("全部").tag("all")
                Text("警告与错误").tag("warn")
                Text("仅错误").tag("error")
            }
            .pickerStyle(.segmented)

            if items.isEmpty {
                ContentUnavailableView(
                    "暂无日志",
                    systemImage: "doc.text.magnifyingglass",
                    description: Text("隧道运行日志将在此脱敏呈现")
                )
            } else {
                ForEach(items) { entry in
                    LogEntryRow(entry: entry)
                }
            }
        } header: {
            Text("实时日志（\(items.count)）")
        }
    }

    private var filteredLogs: [OroLogEntry] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        return appState.logs.reversed().filter { entry in
            guard matchesLogLevel(entry.level) else { return false }
            guard !needle.isEmpty else { return true }
            return entry.message.localizedCaseInsensitiveContains(needle)
                || entry.event.localizedCaseInsensitiveContains(needle)
                || entry.component.localizedCaseInsensitiveContains(needle)
        }
    }

    private func matchesLogLevel(_ level: String) -> Bool {
        switch logLevelFilter {
        case "error":
            return level == "error" || level == "fatal"
        case "warn":
            return level == "warn" || level == "error" || level == "fatal"
        default:
            return true
        }
    }
}

private struct LogEntryRow: View {
    let entry: OroLogEntry

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                OroCapabilityBadge(entry.level.uppercased(), tint: levelColor)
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
            Button("复制日志内容", systemImage: "doc.on.doc") {
                UIPasteboard.general.string = "[\(entry.level.uppercased())] \(entry.event): \(entry.message)"
            }
        }
    }

    private var levelColor: Color {
        switch entry.level {
        case "error", "fatal":
            return .red
        case "warn":
            return .orange
        default:
            return .secondary
        }
    }
}
