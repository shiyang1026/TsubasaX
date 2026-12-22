import OroDesignSystem
import OroShared
import SwiftUI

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
                OroNoticeBanner(
                    style: .info,
                    title: "规则优先级与沙盒说明",
                    message: "用户自定义规则优先于社区 .srs 规则集执行。受 iOS 系统沙盒限制，不支持 PROCESS-NAME 按进程分流。"
                )
            }

            Section("自定义规则（\(items.count)）") {
                if appState.config.userRules.isEmpty {
                    ContentUnavailableView(
                        "暂无自定义规则",
                        systemImage: "line.3.horizontal.decrease.circle",
                        description: Text("点击右上角 + 添加域名或 IP CIDR 规则")
                    )
                } else if items.isEmpty {
                    ContentUnavailableView(
                        "无匹配规则",
                        systemImage: "magnifyingglass",
                        description: Text("尝试调整搜索关键词")
                    )
                } else {
                    ForEach(items) { rule in
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(rule.pattern)
                                    .font(.subheadline.monospaced())
                                    .foregroundStyle(rule.enabled ? .primary : .secondary)
                                Text("\(rule.kind.rawValue) -> \(rule.reject ? "拒绝" : rule.outbound)")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Toggle("", isOn: ruleEnabledBinding(for: rule))
                                .labelsHidden()
                        }
                        .contentShape(Rectangle())
                        .onTapGesture {
                            editingRule = rule
                        }
                    }
                    .onDelete { offsets in
                        let ids = Set(offsets.map { items[$0].id })
                        appState.config.userRules.removeAll { ids.contains($0.id) }
                        appState.saveConfig(requiresReconnect: true)
                    }
                    .onMove(perform: isFiltering ? nil : moveRules)
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle("自定义规则")
        .searchable(text: $searchText, prompt: "搜索域名、IP 或出站策略")
        .toolbar {
            ToolbarItemGroup(placement: .topBarTrailing) {
                if !isFiltering {
                    EditButton()
                }
                Button {
                    showAddRule = true
                } label: {
                    Image(systemName: "plus")
                }
            }
        }
        .sheet(isPresented: $showAddRule) {
            UserRuleEditorSheet(existing: nil).environment(appState)
        }
        .sheet(item: $editingRule) { rule in
            UserRuleEditorSheet(existing: rule).environment(appState)
        }
    }

    private var filteredRules: [UserRule] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return appState.config.userRules }
        return appState.config.userRules.filter { rule in
            rule.pattern.localizedCaseInsensitiveContains(needle)
                || rule.kind.rawValue.localizedCaseInsensitiveContains(needle)
                || rule.outbound.localizedCaseInsensitiveContains(needle)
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
        _outbound = State(initialValue: existing?.outbound ?? OroConstants.groupDefault)
        _reject = State(initialValue: existing?.reject ?? false)
        _enabled = State(initialValue: existing?.enabled ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("匹配条件") {
                    Picker("匹配类型", selection: $kind) {
                        ForEach(RuleMatcherKind.iosSupportedCases) { item in
                            Text(item.rawValue).tag(item)
                        }
                    }
                    TextField(patternPlaceholder, text: $pattern)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("动作与出站") {
                    Toggle("启用此规则", isOn: $enabled)
                    Toggle("拒绝连接（REJECT）", isOn: $reject)
                    if !reject {
                        Picker("目标出站", selection: $outbound) {
                            ForEach(availableOutbounds, id: \.self) { tag in
                                Text(tag).tag(tag)
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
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
            OroConstants.groupDefault,
            OroConstants.groupAI,
            OroConstants.groupDirectCN,
            OroConstants.outboundDirect,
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
            errorMessage = "请输入有效的 IPv4/IPv6 CIDR 格式（如 192.0.2.0/24）"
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
            errorMessage = "所选目标出站已失效，请重新选择有效策略组或节点"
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
        dismiss()
    }
}
