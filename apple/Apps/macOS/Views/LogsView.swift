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
                        MacEmptyStateView(
                            symbol: "text.alignleft",
                            title: store.entries.isEmpty ? "暂无日志输出" : "无匹配日志",
                            detail: appState.isActive
                                ? "实时日志将在有事件产生时自动显示"
                                : "启动代理或触发操作后在此查看脱敏日志"
                        )
                    } else {
                        stream(entries)
                    }
                    Rectangle()
                        .fill(MacPalette.separator(scheme).opacity(0.75))
                        .frame(height: 0.5)
                    footer(displayedCount: entries.count)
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
                    width: 26,
                    isHighlighted: store.isPaused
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
                        LogLineRow(entry: entry) {
                            let time = LogTimestamp.string(from: entry.timestamp)
                            let line = "\(time) [\(entry.badgeText)] \(entry.message)"
                            appState.copyText(line, toastMessage: "已复制日志行")
                        }
                        .id(entry.id)
                    }
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 10)
            }
            .onAppear { proxy.scrollTo(entries.last?.id, anchor: .bottom) }
            .onChange(of: entries.last?.id) { _, newLast in
                guard !store.isPaused, let newLast else { return }
                proxy.scrollTo(newLast, anchor: .bottom)
            }
        }
    }

    private func footer(displayedCount: Int) -> some View {
        let source = if store.isPaused {
            "已暂停滚动"
        } else if appState.isActive {
            "实时流式接入"
        } else {
            "离线记录"
        }
        let dotColor: Color = if store.isPaused {
            MacPalette.warning(scheme)
        } else if appState.isActive {
            MacPalette.connected(scheme)
        } else {
            MacPalette.tertiaryText(scheme)
        }
        let usage = String(format: "%.1f", Double(store.diskUsageBytes) / 1_048_576)
        let summary = "\(source) · \(String(displayedCount)) 条 · 滚动日志 \(usage) / 50 MiB（保留 7 天）"
        return HStack {
            HStack(spacing: 6) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 6, height: 6)
                Text(verbatim: summary)
            }
            Spacer()
            MacLinkButton(title: "在访达中显示", fontSize: 11, weight: .medium, chevronSize: 9) {
                appState.revealLogsInFinder()
            }
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(MacPalette.tertiaryText(scheme))
        .padding(.horizontal, 16)
        .frame(height: 34)
    }
}

private struct LogLineRow: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let entry: MacLogLineItem
    let onCopy: () -> Void

    var body: some View {
        let parsed = DesktopLogPayload(entry.message)
        let level = entry.normalizedLevel
        let accent = accentColor(level)
        let isHighlighted = level == .warning || level == .error
        let timestamp = LogTimestamp.string(from: entry.timestamp)

        HStack(alignment: .center, spacing: 8) {
            Capsule()
                .fill(isHighlighted ? accent : accent.opacity(scheme == .dark ? 0.25 : 0.18))
                .frame(width: 2.5, height: 15)

            Text(verbatim: timestamp)
                .font(.system(size: 11, design: .monospaced).monospacedDigit())
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .frame(width: 82, alignment: .leading)

            Text(verbatim: entry.badgeText)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
                .frame(width: 38, height: 17)
                .background(
                    accent.opacity(scheme == .dark ? (isHighlighted ? 0.22 : 0.14) : (isHighlighted ? 0.14 : 0.09)),
                    in: RoundedRectangle(cornerRadius: 4.5, style: .continuous)
                )

            Text(verbatim: parsed.module)
                .font(.system(size: 11, weight: .medium, design: .monospaced))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .frame(width: 60, alignment: .leading)
                .lineLimit(1)

            Text(verbatim: parsed.message)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(
                    isHighlighted && scheme == .dark ? Color.white.opacity(0.96) : MacPalette.primaryText(scheme)
                )
                .textSelection(.enabled)
                .lineLimit(1)

            Spacer(minLength: 4)

            if isHovered {
                MacSoftCopyButton(help: "复制日志行", action: onCopy)
            }
        }
        .padding(.horizontal, 10)
        .frame(height: 27)
        .background(
            rowFill(accent: accent, isHighlighted: isHighlighted),
            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
        )
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        .onHover { isHovered = $0 }
        .help(entry.message)
    }

    private func rowFill(accent: Color, isHighlighted: Bool) -> Color {
        if isHighlighted {
            return accent.opacity(isHovered ? (scheme == .dark ? 0.16 : 0.12) : (scheme == .dark ? 0.11 : 0.08))
        }
        return isHovered ? MacPalette.subtleFill(scheme).opacity(0.65) : .clear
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
