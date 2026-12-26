import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct CustomRuleSetEditorSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let existing: CustomRuleSetConfig?

    @State private var tag: String
    @State private var url: String
    @State private var format: CustomRuleSetFormat
    @State private var outbound: String
    @State private var reject: Bool
    @State private var enabled: Bool
    @State private var errorMessage: String?

    init(existing: CustomRuleSetConfig?) {
        self.existing = existing
        _tag = State(initialValue: existing?.tag ?? "")
        _url = State(initialValue: existing?.url ?? "")
        _format = State(initialValue: existing?.format ?? .auto)
        _outbound = State(initialValue: existing?.outbound ?? TsubasaXConstants.groupDefault)
        _reject = State(initialValue: existing?.reject ?? false)
        _enabled = State(initialValue: existing?.enabled ?? true)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("规则集来源") {
                    TextField("唯一标识（如 custom-ads）", text: $tag)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(existing != nil)
                    TextField("远程地址（https://...srs 或 .json）", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Picker("格式", selection: $format) {
                        ForEach(CustomRuleSetFormat.allCases) { item in
                            Text(item.displayTitle).tag(item)
                        }
                    }
                    Text("仅支持 sing-box 原生 .srs 二进制与 JSON source，宿主应用下载编译后供扩展离线加载。")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }

                Section("命中动作") {
                    Toggle("启用该规则集", isOn: $enabled)
                    Toggle("拦截匹配流量", isOn: $reject)
                    if !reject {
                        Picker("目标出口", selection: $outbound) {
                            ForEach(availableOutbounds, id: \.self) { item in
                                Text(OutboundDisplayName.displayName(for: item)).tag(item)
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
            .navigationTitle(existing == nil ? "添加自定义规则集" : "编辑自定义规则集")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "添加" : "保存") {
                        save()
                    }
                    .disabled(
                        tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    )
                }
            }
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

    private func save() {
        let trimmedTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CustomRuleSetConfig.isValidTag(trimmedTag) else {
            errorMessage = "标识仅支持字母、数字、点、下划线与连字符，不可与内置规则集重名"
            return
        }
        let duplicate = appState.config.customRuleSets.contains {
            $0.id != existing?.id && $0.tag == trimmedTag
        }
        guard !duplicate else {
            errorMessage = "已存在相同标识的自定义规则集"
            return
        }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmedURL),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "https" || scheme == "http",
              let host = parsed.host,
              !host.isEmpty
        else {
            errorMessage = "请输入有效的 http/https 规则集地址"
            return
        }
        if enabled, !reject, !appState.config.effectiveOutboundTags().contains(outbound) {
            errorMessage = "所选目标出口已失效，请重新选择有效策略组或节点"
            return
        }

        let updated = CustomRuleSetConfig(
            id: existing?.id ?? UUID(),
            tag: trimmedTag,
            url: trimmedURL,
            format: format,
            outbound: reject ? TsubasaXConstants.outboundBlock : outbound,
            reject: reject,
            enabled: enabled
        )
        if existing == nil {
            appState.addCustomRuleSet(updated)
        } else {
            appState.updateCustomRuleSet(updated)
        }
        dismiss()
    }
}
