import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct UserRulesView: View {
    @Environment(AppState.self) private var appState
    @State private var showAddRule = false
    @State private var editingRule: UserRule?
    @State private var searchText = ""

    var body: some View {
        let items = filteredRules
        let isFiltering = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty

        List {
            Section {
                if appState.config.userRules.isEmpty {
                    ContentUnavailableView("暂无自定义规则", systemImage: "line.3.horizontal.decrease.circle")
                } else if items.isEmpty {
                    ContentUnavailableView("无匹配规则", systemImage: "magnifyingglass")
                } else {
                    ForEach(items) { rule in
                        ruleRow(rule)
                    }
                    .onDelete { offsets in
                        let ids = Set(offsets.map { items[$0].id })
                        appState.config.userRules.removeAll { ids.contains($0.id) }
                        appState.saveConfig(requiresReconnect: true)
                    }
                    .onMove(perform: isFiltering ? nil : { from, to in
                        moveRules(from: from, to: to)
                    })
                }
            } header: {
                Text("规则 · \(items.count)")
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("自定义规则")
        .navigationBarTitleDisplayMode(.inline)
        .searchable(text: $searchText, prompt: "搜索域名、IP 或目标策略")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                Button {
                    appState.observabilitySegment = .dns
                    appState.selectedTab = .observability
                } label: {
                    Image(systemName: "magnifyingglass.circle")
                }
                .accessibilityLabel("规则试算与 DNS 决策")

                if !isFiltering {
                    EditButton()
                }
                Button {
                    showAddRule = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("新增自定义规则")
            }
        }
        .sheet(isPresented: $showAddRule) {
            UserRuleEditorSheet(existing: nil).environment(appState)
        }
        .sheet(item: $editingRule) { rule in
            UserRuleEditorSheet(existing: rule).environment(appState)
        }
    }

    private func ruleRow(_ rule: UserRule) -> some View {
        HStack(spacing: TsubasaXSpacing.sm) {
            Button {
                editingRule = rule
            } label: {
                VStack(alignment: .leading, spacing: 2) {
                    Text(rule.pattern)
                        .font(.subheadline.monospaced())
                        .foregroundStyle(rule.enabled ? Color.primary : Color.secondary)
                    Text(
                        "\(ruleKindDisplayName(rule.kind)) › "
                            + OutboundDisplayName.ruleActionTitle(reject: rule.reject, outbound: rule.outbound)
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle("启用规则 \(rule.pattern)", isOn: ruleEnabledBinding(for: rule))
                .labelsHidden()
        }
    }

    private var filteredRules: [UserRule] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return appState.config.userRules }
        return appState.config.userRules.filter { rule in
            rule.pattern.localizedCaseInsensitiveContains(needle)
                || rule.kind.rawValue.localizedCaseInsensitiveContains(needle)
                || rule.outbound.localizedCaseInsensitiveContains(needle)
                || OutboundDisplayName.ruleActionTitle(reject: rule.reject, outbound: rule.outbound)
                .localizedCaseInsensitiveContains(needle)
        }
    }

    private func moveRules(from: IndexSet, to: Int) {
        appState.config.userRules.move(fromOffsets: from, toOffset: to)
        appState.saveConfig(requiresReconnect: true)
    }

    private func ruleEnabledBinding(for rule: UserRule) -> Binding<Bool> {
        Binding(
            get: { rule.enabled },
            set: { enabled in
                if enabled, !rule.reject,
                   !appState.config.effectiveOutboundTags().contains(rule.outbound)
                {
                    editingRule = rule
                    return
                }
                if let idx = appState.config.userRules.firstIndex(where: { $0.id == rule.id }) {
                    appState.config.userRules[idx].enabled = enabled
                    appState.saveConfig(requiresReconnect: true)
                }
            }
        )
    }

    private func ruleKindDisplayName(_ kind: RuleMatcherKind) -> String {
        switch kind {
        case .domainSuffix:
            return "域名后缀"
        case .domain:
            return "完整域名"
        case .domainKeyword:
            return "域名关键词"
        case .domainRegex:
            return "域名正则"
        case .ipCIDR:
            return "IP 网段"
        case .processName:
            return "进程名"
        }
    }
}

private struct UserRuleEditorSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let existing: UserRule?

    @State private var kind: RuleMatcherKind
    @State private var pattern: String
    @State private var outbound: String
    @State private var reject: Bool
    @State private var enabled: Bool
    @State private var errorMessage: String?

    init(existing: UserRule?) {
        self.existing = existing
        _kind = State(initialValue: existing?.kind ?? .domainSuffix)
        _pattern = State(initialValue: existing?.pattern ?? "")
        _outbound = State(initialValue: existing?.outbound ?? TsubasaXConstants.groupDefault)
        _reject = State(initialValue: existing?.reject ?? false)
        _enabled = State(initialValue: existing?.enabled ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("匹配条件") {
                    Picker("匹配类型", selection: $kind) {
                        ForEach(RuleMatcherKind.iosSupportedCases) { item in
                            Text(matcherTitle(item)).tag(item)
                        }
                    }
                    TextField(patternPlaceholder, text: $pattern)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("动作与出口") {
                    Toggle("启用此规则", isOn: $enabled)
                    Toggle("拦截连接", isOn: $reject)
                    if !reject {
                        Picker("目标出口", selection: $outbound) {
                            ForEach(availableOutbounds, id: \.self) { tag in
                                Text(OutboundDisplayName.displayName(for: tag)).tag(tag)
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle(existing == nil ? "新增规则" : "编辑规则")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "添加" : "保存") {
                        saveRule()
                    }
                    .disabled(pattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func matcherTitle(_ item: RuleMatcherKind) -> String {
        switch item {
        case .domainSuffix:
            return "域名后缀（DOMAIN-SUFFIX）"
        case .domain:
            return "完整域名（DOMAIN）"
        case .domainKeyword:
            return "域名关键词（DOMAIN-KEYWORD）"
        case .domainRegex:
            return "域名正则（DOMAIN-REGEX）"
        case .ipCIDR:
            return "IP 网段（IP-CIDR）"
        case .processName:
            return item.rawValue
        }
    }

    private var patternPlaceholder: String {
        switch kind {
        case .ipCIDR:
            return "例如 198.51.100.0/24"
        case .domainSuffix:
            return "例如 example.com"
        case .domain:
            return "例如 api.example.com"
        case .domainKeyword:
            return "例如 openai"
        case .domainRegex:
            return "例如 ^.*\\.example\\.com$"
        case .processName:
            return ""
        }
    }

    private var availableOutbounds: [String] {
        var list = [
            TsubasaXConstants.groupDefault,
            TsubasaXConstants.groupAI,
            TsubasaXConstants.groupDirectCN,
            TsubasaXConstants.outboundDirect,
        ]
        list.append(contentsOf: appState.config.customGroups.map(\.tag))
        list.append(contentsOf: appState.config.activeNodes.map(\.name))
        if !outbound.isEmpty, !list.contains(outbound) {
            list.append(outbound)
        }
        return list
    }

    private func saveRule() {
        let trimmed = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "规则匹配值不能为空"
            return
        }
        if kind == .ipCIDR, !IPv4CIDR.isValidCIDR(trimmed) {
            errorMessage = "请输入有效的 IPv4/IPv6 网段格式（如 192.0.2.0/24）"
            return
        }
        if kind == .domainRegex {
            do {
                _ = try NSRegularExpression(pattern: trimmed)
            } catch {
                errorMessage = "正则表达式语法无效：\(error.localizedDescription)"
                return
            }
        }
        if enabled, !reject, !appState.config.effectiveOutboundTags().contains(outbound) {
            errorMessage = "所选目标出口已失效，请重新选择有效策略组或节点"
            return
        }
        if let existing,
           let idx = appState.config.userRules.firstIndex(where: { $0.id == existing.id })
        {
            appState.config.userRules[idx].kind = kind
            appState.config.userRules[idx].pattern = trimmed
            appState.config.userRules[idx].outbound = outbound
            appState.config.userRules[idx].reject = reject
            appState.config.userRules[idx].enabled = enabled
        } else {
            let rule = UserRule(
                kind: kind,
                pattern: trimmed,
                outbound: outbound,
                reject: reject,
                enabled: enabled
            )
            appState.config.userRules.append(rule)
        }
        appState.saveConfig(requiresReconnect: true)
        if enabled, appState.isTunnelActive {
            let ruleKind = kind
            let rulePattern = trimmed
            Task {
                let closed = await appState.closeConnectionsMatching(kind: ruleKind, pattern: rulePattern)
                if closed > 0 {
                    appState.showToast("已断开 \(closed) 条匹配存量连接", style: .success)
                }
            }
        }
        dismiss()
    }
}
