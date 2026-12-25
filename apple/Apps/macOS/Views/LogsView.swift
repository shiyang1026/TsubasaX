import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct LogsView: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    @Bindable var store: MacLogStore
    @FocusState private var isSearchFocused: Bool

    var body: some View {
        MacPageScaffold(title: MacNavigationTab.logs.title) {
            toolbar
        } content: {
            MacCard(padding: 0, cornerRadius: 14) {
                VStack(spacing: 0) {
                    let entries = store.filteredEntries
                    if entries.isEmpty {
                        emptyState
                    } else {
                        stream(entries)
                    }
                    footer
                }
                .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, MacLayout.pageHorizontalPadding)
            .padding(.top, 2)
            .padding(.bottom, MacLayout.pageBottomPadding)
        }
        .background {
            Button("") { isSearchFocused = true }
                .keyboardShortcut("f", modifiers: .command)
                .hidden()
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            MacGlassSegmented(
                options: LogFilterLevel.allCases,
                selection: store.filterLevel,
                metrics: .dense,
                title: \.title,
                onSelect: { store.filterLevel = $0 }
            )
            MacSearchPill(
                prompt: "过滤关键字",
                text: $store.searchText,
                width: 168,
                showsShortcutHint: true,
                focus: $isSearchFocused
            )
            MacGlassIconGroup(height: 28) {
                MacGlassIconButton(
                    systemImage: store.isPaused ? "play.fill" : "pause.fill",
                    help: store.isPaused ? "继续接收日志" : "暂停滚动输出",
                    fontSize: 10.5,
                    weight: .regular,
                    width: 26
                ) {
                    store.isPaused.toggle()
                }
                MacGlassIconButton(
                    systemImage: "trash",
                    help: "清空当前视图日志",
                    fontSize: 11.5,
                    weight: .regular,
                    width: 26
                ) {
                    store.clear()
                }
                exportButton
            }
        }
    }

    private var exportButton: some View {
        Button {
            appState.exportDiagnosticBundle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "square.and.arrow.up")
                    .font(.system(size: 11))
                Text("诊断包")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(MacPalette.primaryText(scheme))
            .padding(.horizontal, 8)
            .frame(height: 26)
            .contentShape(Rectangle())
        }
        .buttonStyle(MacPressableStyle())
        .help("导出脱敏诊断包 (≤ 20 MiB)")
    }

    private func stream(_ entries: [MacLogLineItem]) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(entries) { entry in
                        LogLineRow(entry: entry)
                            .id(entry.id)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 12)
            }
            .onAppear { proxy.scrollTo(entries.last?.id, anchor: .bottom) }
            .onChange(of: entries.last?.id) { _, newLast in
                guard !store.isPaused, let newLast else { return }
                proxy.scrollTo(newLast, anchor: .bottom)
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "text.alignleft")
                .font(.system(size: 20))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            Text(store.entries.isEmpty ? "暂无日志输出" : "无匹配日志")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MacPalette.primaryText(scheme))
            Text(appState.isActive ? "实时日志将在有事件产生时自动显示" : "启动代理或触发操作后在此查看脱敏日志")
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        let source = appState.isActive ? "实时流式接入" : "离线记录"
        let usage = String(format: "%.1f", Double(store.diskUsageBytes) / 1_048_576)
        return HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(appState.isActive ? MacPalette.connected(scheme) : MacPalette.tertiaryText(scheme))
                    .frame(width: 6, height: 6)
                Text("\(source) · 滚动日志 \(usage) / 50 MiB（保留 7 天）")
            }
            Spacer()
            Button {
                appState.revealLogsInFinder()
            } label: {
                Text("在访达中显示 ›")
                    .foregroundStyle(MacPalette.brand(scheme))
            }
            .buttonStyle(.plain)
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(MacPalette.tertiaryText(scheme))
        .padding(.horizontal, 16)
        .frame(height: 34)
    }
}

private struct LogLineRow: View {
    @Environment(\.colorScheme) private var scheme
    let entry: MacLogLineItem

    var body: some View {
        let parsed = DesktopLogPayload(entry.message)
        let level = entry.normalizedLevel
        let accent = accentColor(level)
        let isHighlighted = level == .warning || level == .error
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Capsule()
                .fill(isHighlighted ? accent : Color.clear)
                .frame(width: 2.5, height: 14)
            Text(LogTimestamp.string(from: entry.timestamp))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .frame(width: 90, alignment: .leading)
            Text(entry.badgeText)
                .fontWeight(.semibold)
                .foregroundStyle(accent)
                .frame(width: 38, alignment: .leading)
            Text(parsed.module)
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .frame(width: 56, alignment: .leading)
            Text(parsed.message)
                .foregroundStyle(
                    isHighlighted && scheme == .dark ? Color.white.opacity(0.96) : MacPalette.primaryText(scheme)
                )
                .textSelection(.enabled)
            Spacer(minLength: 0)
        }
        .lineLimit(1)
        .font(.system(size: 11.5, design: .monospaced))
        .padding(.horizontal, 12)
        .frame(height: 27)
        .background(
            isHighlighted ? accent.opacity(0.09) : Color.clear,
            in: RoundedRectangle(cornerRadius: 5, style: .continuous)
        )
        .help(entry.message)
    }

    private func accentColor(_ level: LogFilterLevel) -> Color {
        switch level {
        case .error: return MacPalette.danger(scheme)
        case .warning: return MacPalette.warning(scheme)
        case .info, .all: return MacPalette.brand(scheme)
        }
    }
}

@MainActor
enum LogTimestamp {
    private static let formatter: DateFormatter = {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "HH:mm:ss.SSS"
        return formatter
    }()

    static func string(from date: Date) -> String {
        formatter.string(from: date)
    }
}
