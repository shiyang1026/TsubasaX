import OroDesignSystem
import OroShared
import SwiftUI
import UIKit

struct ObservabilityView: View {
    @Environment(AppState.self) private var appState
    @State private var searchText = ""
    @State private var logLevelFilter = "all"
    @State private var showSandboxInfo = false
    @State private var showDiagnosticSheet = false
    @State private var showCloseAllConfirmation = false
    @State private var showClearHistoryConfirmation = false

    var body: some View {
        @Bindable var state = appState

        NavigationStack {
            Group {
                if appState.observabilitySegment == .overview {
                    overviewScrollContent(segment: $state.observabilitySegment)
                } else {
                    listBasedContent(segment: $state.observabilitySegment)
                }
            }
            .navigationTitle("观测")
            .task(id: appState.observabilitySegment) {
                await appState.refreshObservabilityNow()
            }
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    ObservabilityToolbarControls(
                        onShowSandboxInfo: { showSandboxInfo = true },
                        onShowDiagnostics: { showDiagnosticSheet = true },
                        onRequestCloseAll: { showCloseAllConfirmation = true },
                        onRequestClearHistory: { showClearHistoryConfirmation = true }
                    )
                }
            }
            .alert("关于 iOS 观测范围", isPresented: $showSandboxInfo) {
                Button("知道了", role: .cancel) {}
            } message: {
                Text("受 iOS 系统沙盒机制限制，代理扩展无法识别单个应用名称；活跃连接按目标域名与 IP 呈现。")
            }
            .sheet(isPresented: $showDiagnosticSheet) {
                DiagnosticExportSheet()
                    .environment(appState)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .confirmationDialog(
                "确认断开全部活跃连接？",
                isPresented: $showCloseAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("全部断开", role: .destructive) {
                    Task { await appState.closeAllConnections() }
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog(
                "确认清除已保存的历史日志？",
                isPresented: $showClearHistoryConfirmation,
                titleVisibility: .visible
            ) {
                Button("清除历史日志", role: .destructive) {
                    Task { await appState.clearPersistedLogs() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清空磁盘上的应用与扩展日志，不影响节点、订阅与规则配置。")
            }
        }
    }

    private func overviewScrollContent(segment: Binding<ObservabilitySegment>) -> some View {
        ScrollView {
            VStack(spacing: OroSpacing.lg) {
                segmentPicker(selection: segment)

                OroSurfaceCard {
                    TrafficRateChartCard(
                        samples: appState.telemetry.trafficSamples,
                        uploadTotal: UInt64(max(0, appState.telemetry.coreStatus.uploadTotal)),
                        downloadTotal: UInt64(max(0, appState.telemetry.coreStatus.downloadTotal))
                    )
                }

                OroSurfaceCard {
                    LinkQualityCard(
                        telemetry: appState.telemetry.coreStatus.primaryTsubasaTelemetry,
                        memoryStats: appState.telemetry.coreStatus.memory
                    )
                }

                if appState.isTunnelActive {
                    TunnelMaintenanceCard()
                }
            }
            .padding(.horizontal, OroSpacing.lg)
            .padding(.vertical, OroSpacing.md)
            .oroReadableWidth(OroLayout.telemetryReadableMaxWidth)
        }
        .background(OroPalette.groupedBackground)
        .refreshable {
            await appState.refreshObservabilityNow()
        }
    }

    private func listBasedContent(segment: Binding<ObservabilitySegment>) -> some View {
        List {
            Section {
                segmentPicker(selection: segment)
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
            }

            if appState.observabilitySegment == .connections {
                ConnectionsListSection(searchText: searchText)
            } else {
                LogsListSection(searchText: searchText, logLevelFilter: $logLevelFilter)
            }
        }
        .listStyle(.insetGrouped)
        .searchable(text: $searchText, prompt: searchPrompt)
        .refreshable {
            await appState.refreshObservabilityNow()
        }
    }

    private func segmentPicker(selection: Binding<ObservabilitySegment>) -> some View {
        Picker("观测视图", selection: selection) {
            ForEach(ObservabilitySegment.allCases) { seg in
                Text(seg.rawValue).tag(seg)
            }
        }
        .pickerStyle(.segmented)
        .sensoryFeedback(.selection, trigger: appState.observabilitySegment)
    }

    private var searchPrompt: String {
        appState.observabilitySegment == .connections ? "搜索域名、IP、规则或出口" : "搜索日志关键词或事件"
    }
}

private struct TunnelMaintenanceCard: View {
    @Environment(AppState.self) private var appState
    @State private var actionFeedbackCounter = 0

    var body: some View {
        OroSurfaceCard {
            VStack(alignment: .leading, spacing: OroSpacing.md) {
                Text("连接维护")
                    .font(.subheadline.weight(.semibold))

                ViewThatFits(in: .horizontal) {
                    HStack(spacing: OroSpacing.sm) {
                        maintenanceButtons
                    }
                    VStack(alignment: .leading, spacing: OroSpacing.sm) {
                        maintenanceButtons
                    }
                }
            }
        }
        .sensoryFeedback(.impact(weight: .light), trigger: actionFeedbackCounter)
    }

    @ViewBuilder
    private var maintenanceButtons: some View {
        Button {
            actionFeedbackCounter += 1
            Task { await appState.triggerMemoryReclaim() }
        } label: {
            Label("回收扩展内存", systemImage: "memorychip")
                .font(.footnote.weight(.medium))
        }
        .buttonStyle(.bordered)

        Button {
            actionFeedbackCounter += 1
            Task { await appState.triggerNetworkReset() }
        } label: {
            Label("重置底层连接", systemImage: "arrow.clockwise")
                .font(.footnote.weight(.medium))
        }
        .buttonStyle(.bordered)
    }
}

private struct ObservabilityToolbarControls: View {
    @Environment(AppState.self) private var appState
    let onShowSandboxInfo: @MainActor () -> Void
    let onShowDiagnostics: @MainActor () -> Void
    let onRequestCloseAll: @MainActor () -> Void
    let onRequestClearHistory: @MainActor () -> Void

    var body: some View {
        switch appState.observabilitySegment {
        case .overview:
            Button(action: onShowDiagnostics) {
                Image(systemName: "doc.zipper")
            }
            .accessibilityLabel("导出脱敏诊断包")
        case .connections:
            Button(action: onShowSandboxInfo) {
                Image(systemName: "info.circle")
            }
            .accessibilityLabel("说明")

            Button("全部断开", role: .destructive, action: onRequestCloseAll)
                .disabled(!appState.isTunnelActive || appState.telemetry.connections.connections.isEmpty)
        case .logs:
            Menu {
                Button("清空当前屏幕", systemImage: "eraser") {
                    appState.clearVisibleLogs()
                }
                .disabled(appState.telemetry.logs.isEmpty)

                Button("清除已保存的历史日志", systemImage: "trash", role: .destructive, action: onRequestClearHistory)
            } label: {
                Image(systemName: "trash")
            }
            .accessibilityLabel("清理日志")

            Button(action: onShowDiagnostics) {
                Image(systemName: "square.and.arrow.up")
            }
            .accessibilityLabel("导出脱敏诊断包")
        }
    }
}

private struct ConnectionsListSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let searchText: String

    var body: some View {
        let items = NodeQueryPlanner.filterConnections(
            appState.telemetry.connections.connections,
            searchText: searchText
        )
        Section {
            if !appState.isTunnelActive {
                ContentUnavailableView(
                    "隧道未连接",
                    systemImage: "network.slash",
                    description: Text("开启代理连接后展示实时活跃连接")
                )
            } else if items.isEmpty {
                ContentUnavailableView(
                    "暂无匹配的活跃连接",
                    systemImage: "tray",
                    description: Text("产生网络请求后将按目标域名与 IP 实时显示")
                )
            } else {
                summaryRow
                ForEach(items) { conn in
                    ConnectionItemRow(
                        conn: conn,
                        accentTint: OroPalette.transitioning(for: colorScheme)
                    )
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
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
        let uploadBytes = UInt64(max(0, appState.telemetry.connections.uploadTotal))
        let downloadBytes = UInt64(max(0, appState.telemetry.connections.downloadTotal))
        let upText = ByteRateFormatter.formatDecimalBytes(uploadBytes)
        let downText = ByteRateFormatter.formatDecimalBytes(downloadBytes)
        return HStack {
            Text("总计 \(appState.telemetry.connections.totalCount) 条")
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
            if appState.telemetry.connections.truncated {
                OroCapabilityBadge("已截断")
            }
            Spacer()
            Text("↑\(upText) ↓\(downText)")
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(.secondary)
                .contentTransition(.numericText())
        }
    }
}

private struct ConnectionItemRow: View {
    let conn: ConnectionItem
    let accentTint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: OroSpacing.sm) {
                Text(conn.displayTarget)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                Spacer(minLength: OroSpacing.xs)
                OroCapabilityBadge(conn.network.uppercased(), tint: accentTint)
            }
            HStack {
                Text("\(conn.rule) -> \(OutboundDisplayName.displayName(for: conn.primaryOutbound))")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: OroSpacing.sm)
                Text(
                    "↑\(ByteRateFormatter.formatDecimalBytes(UInt64(max(0, conn.upload)))) "
                        + "↓\(ByteRateFormatter.formatDecimalBytes(UInt64(max(0, conn.download))))"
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
        let items = NodeQueryPlanner.filterLogs(
            appState.telemetry.logs,
            levelFilter: logLevelFilter,
            searchText: searchText
        )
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
                    description: Text("运行日志将在此脱敏呈现")
                )
            } else {
                ForEach(items) { entry in
                    LogEntryRow(entry: entry)
                }
            }
        } header: {
            Text("运行日志（\(items.count)）")
        }
    }
}

private struct LogEntryRow: View {
    @Environment(\.colorScheme) private var colorScheme
    let entry: OroLogEntry

    var body: some View {
        VStack(alignment: .leading, spacing: OroSpacing.xs) {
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
            return OroPalette.danger(for: colorScheme)
        case "warn":
            return OroPalette.warning(for: colorScheme)
        default:
            return .secondary
        }
    }
}
