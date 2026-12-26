import AppKit
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared
import UniformTypeIdentifiers

private enum RulesSegment: String, CaseIterable, Identifiable {
    case customRules
    case rulesets
    case diagnostics

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .customRules: return "自定义规则"
        case .rulesets: return "规则集"
        case .diagnostics: return "试算与 DNS"
        }
    }
}

private enum RuleColumns {
    static let checkbox: CGFloat = 18
    static let priority: CGFloat = 22
    static let kind: CGFloat = 78
    static let note: CGFloat = 108
    static let outbound: CGFloat = 92
}

struct RulesView: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState

    @State private var segment: RulesSegment = .customRules
    @State private var searchText = ""
    @State private var showNewRuleSheet = false
    @State private var editingRule: UserRule?
    @State private var prefilledRuleKind: RuleMatcherKind = .domainSuffix
    @State private var prefilledRulePattern = ""
    @State private var showNewCustomRuleSet = false
    @State private var editingCustomRuleSet: CustomRuleSetConfig?

    var body: some View {
        MacPageScaffold(title: MacNavigationTab.rules.title) {
            toolbar
        } content: {
            Group {
                switch segment {
                case .customRules:
                    rulesTableCard
                case .rulesets:
                    MacRulesetsView(
                        appState: appState,
                        onAddCustomRuleSet: { showNewCustomRuleSet = true },
                        onEditCustomRuleSet: { editingCustomRuleSet = $0 }
                    )
                case .diagnostics:
                    MacRuleDiagnosticsView(appState: appState) { kind, pattern in
                        prefilledRuleKind = kind
                        prefilledRulePattern = pattern
                        showNewRuleSheet = true
                    }
                }
            }
            .padding(.horizontal, MacLayout.pageHorizontalPadding)
            .padding(.top, 2)
            .padding(.bottom, MacLayout.pageBottomPadding)
        }
        .sheet(isPresented: $showNewRuleSheet) {
            RuleEditorSheet(
                appState: appState,
                existingRule: nil,
                initialKind: prefilledRuleKind,
                initialPattern: prefilledRulePattern
            )
        }
        .sheet(item: $editingRule) { rule in
            RuleEditorSheet(
                appState: appState,
                existingRule: rule,
                initialKind: rule.kind,
                initialPattern: rule.pattern
            )
        }
        .sheet(isPresented: $showNewCustomRuleSet) {
            CustomRuleSetEditorSheet(appState: appState, existing: nil)
        }
        .sheet(item: $editingCustomRuleSet) { ruleSet in
            CustomRuleSetEditorSheet(appState: appState, existing: ruleSet)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            MacGlassSegmented(
                options: RulesSegment.allCases,
                selection: segment,
                title: \.title,
                onSelect: { segment = $0 }
            )
            if segment == .customRules {
                MacSearchPill(prompt: "搜索规则", text: $searchText, width: 150)
                addRuleMenu
            } else if segment == .rulesets {
                MacGlassIconGroup(height: 28) {
                    MacGlassIconButton(systemImage: "arrow.clockwise", help: "同步全部规则集") {
                        Task { await appState.syncCustomRulesets(tags: nil, includeBuiltin: true) }
                    }
                    .disabled(appState.isUpdatingRulesets)
                    MacGlassIconButton(systemImage: "plus", help: "添加自定义远程规则集") {
                        showNewCustomRuleSet = true
                    }
                }
            }
        }
    }

    private var addRuleMenu: some View {
        MacGlassPill {
            Menu {
                Button("新建分流规则…") {
                    prefilledRuleKind = .domainSuffix
                    prefilledRulePattern = ""
                    showNewRuleSheet = true
                }
                Button("从「应用程序」选取 App…") {
                    pickApplicationBundleForProcessRule()
                }
            } label: {
                HStack(spacing: 3) {
                    Image(systemName: "plus")
                        .font(.system(size: 12.5, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }
                .padding(.horizontal, 10)
                .frame(height: 28)
                .contentShape(Capsule())
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()
        }
        .help("添加自定义规则")
    }

    private var filteredRules: [(index: Int, rule: UserRule)] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return appState.config.userRules.enumerated().compactMap { idx, rule in
            guard !query.isEmpty else { return (idx + 1, rule) }
            let hit = rule.pattern.lowercased().contains(query)
                || rule.note.lowercased().contains(query)
                || rule.outbound.lowercased().contains(query)
                || rule.kind.desktopChineseLabel.lowercased().contains(query)
            return hit ? (idx + 1, rule) : nil
        }
    }

    private var rulesTableCard: some View {
        let shape = RoundedRectangle(cornerRadius: 14, style: .continuous)
        let rows = filteredRules
        return VStack(spacing: 0) {
            tableHeader
            Rectangle().fill(MacPalette.separator(scheme)).frame(height: 0.5)
            if rows.isEmpty {
                emptyState
            } else {
                ScrollView {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(rows.enumerated()), id: \.element.rule.id) { offset, item in
                            ruleRow(priority: item.index, rule: item.rule, isStriped: !offset.isMultiple(of: 2))
                        }
                    }
                }
            }
            Spacer(minLength: 0)
            footer
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(MacPalette.cardSurface(scheme), in: shape)
        .clipShape(shape)
        .overlay(shape.strokeBorder(MacPalette.separator(scheme), lineWidth: 0.75))
        .shadow(color: scheme == .dark ? .clear : Color.black.opacity(0.03), radius: 8, y: 3)
    }

    private var tableHeader: some View {
        HStack(spacing: 12) {
            Color.clear.frame(width: RuleColumns.checkbox, height: 1)
            Text("#").frame(width: RuleColumns.priority, alignment: .trailing)
            Text("类型").frame(width: RuleColumns.kind, alignment: .leading)
            Text("匹配条件").frame(maxWidth: .infinity, alignment: .leading)
            Text("备注").frame(width: RuleColumns.note, alignment: .leading)
            Text("出口动作").frame(width: RuleColumns.outbound, alignment: .leading)
        }
        .font(.system(size: 11, weight: .semibold))
        .foregroundStyle(MacPalette.secondaryText(scheme))
        .padding(.horizontal, 16)
        .frame(height: 30)
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "arrow.triangle.branch")
                .font(.system(size: 20))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            Text(appState.config.userRules.isEmpty ? "暂无自定义规则" : "无匹配规则")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MacPalette.primaryText(scheme))
            Text("点击右上角 + 添加域名、网段或应用程序分流规则")
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var footer: some View {
        let total = appState.config.userRules.count
        let enabled = appState.config.userRules.count(where: \.enabled)
        let builtinReady = appState.rulesets.count(where: { CustomRuleSetConfig.builtinTags.contains($0.tag) })
        let customCount = appState.config.customRuleSets.count
        let totalBytes = appState.rulesets.reduce(UInt64(0)) { $0 + UInt64(max(0, $1.size)) }
        let size = totalBytes > 0 ? "（\(ByteRateFormatter.formatBytes(totalBytes))）" : ""
        let customSuffix = customCount > 0 ? " · \(customCount) 自定义" : ""
        return HStack {
            Text("\(total) 条规则 · \(enabled) 条生效 · 按序号自上而下匹配")
            Spacer()
            Button {
                segment = .rulesets
            } label: {
                Text("内置规则集 \(builtinReady)/3 已就绪\(customSuffix)\(size)")
            }
            .buttonStyle(.plain)
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(MacPalette.tertiaryText(scheme))
        .padding(.horizontal, 16)
        .frame(height: 32)
    }
}

extension RulesView {
    private func ruleRow(priority: Int, rule: UserRule, isStriped: Bool) -> some View {
        let isApp = rule.kind == .processName
        return HStack(spacing: 12) {
            MacCheckbox(isOn: rule.enabled, label: "启用规则 \(rule.pattern)") { enabled in
                var copy = rule
                copy.enabled = enabled
                Task { await appState.updateUserRule(copy) }
            }
            .frame(width: RuleColumns.checkbox)

            Text("\(priority)")
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .frame(width: RuleColumns.priority, alignment: .trailing)

            Text(rule.kind.desktopChineseLabel)
                .font(.system(size: 12, weight: isApp ? .medium : .regular))
                .foregroundStyle(isApp ? MacPalette.primaryText(scheme) : MacPalette.secondaryText(scheme))
                .frame(width: RuleColumns.kind, alignment: .leading)

            Text(rule.pattern)
                .font(.system(size: 12.5, weight: .medium, design: .monospaced))
                .foregroundStyle(rule.enabled ? MacPalette.primaryText(scheme) : MacPalette.tertiaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(rule.note.isEmpty ? "—" : rule.note)
                .font(.system(size: 12))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .lineLimit(1)
                .frame(width: RuleColumns.note, alignment: .leading)

            outboundLabel(for: rule)
                .frame(width: RuleColumns.outbound, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .frame(height: 38)
        .background(isStriped ? MacPalette.zebraStripe(scheme) : .clear)
        .opacity(rule.enabled ? 1.0 : 0.62)
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { editingRule = rule }
        .contextMenu {
            Button("编辑规则…") { editingRule = rule }
            Button("上移优先级") {
                Task { await appState.moveUserRule(id: rule.id, direction: -1) }
            }
            Button("下移优先级") {
                Task { await appState.moveUserRule(id: rule.id, direction: 1) }
            }
            Divider()
            Button("删除", role: .destructive) {
                Task { await appState.deleteUserRule(id: rule.id) }
            }
        }
    }

    private func outboundLabel(for rule: UserRule) -> some View {
        let isDirect = rule.outbound == TsubasaXConstants.outboundDirect || rule.outbound == TsubasaXConstants
            .groupDirectCN
        let dot: Color = if rule.reject {
            MacPalette.danger(scheme)
        } else if isDirect {
            MacPalette.tertiaryText(scheme)
        } else {
            MacPalette.brand(scheme)
        }
        let text: Color = if rule.reject {
            MacPalette.danger(scheme)
        } else if isDirect {
            MacPalette.secondaryText(scheme)
        } else {
            MacPalette.primaryText(scheme)
        }
        let title = if rule.reject {
            "拦截"
        } else {
            rule.outbound == TsubasaXConstants.outboundDirect ? "直连" : rule.outbound
        }
        return HStack(spacing: 6) {
            Circle()
                .fill(dot)
                .frame(width: 6, height: 6)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(text)
                .lineLimit(1)
        }
    }

    private func pickApplicationBundleForProcessRule() {
        let panel = NSOpenPanel()
        panel.title = "选择应用程序以创建进程分流规则"
        panel.directoryURL = URL(fileURLWithPath: "/Applications")
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let appURL = panel.url else { return }

        let executableName = (Bundle(url: appURL)?.object(forInfoDictionaryKey: "CFBundleExecutable") as? String)
            ?? appURL.deletingPathExtension().lastPathComponent
        prefilledRuleKind = .processName
        prefilledRulePattern = executableName
        showNewRuleSheet = true
    }
}
