import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct CustomRuleSetEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let existing: CustomRuleSetConfig?

    @State private var tag: String
    @State private var url: String
    @State private var format: CustomRuleSetFormat
    @State private var outbound: String
    @State private var reject: Bool
    @State private var enabled: Bool
    @State private var errorMessage: String?
    @State private var showDeleteConfirm = false

    init(appState: MacAppState, existing: CustomRuleSetConfig?) {
        self.appState = appState
        self.existing = existing
        _tag = State(initialValue: existing?.tag ?? "")
        _url = State(initialValue: existing?.url ?? "")
        _format = State(initialValue: existing?.format ?? .auto)
        _outbound = State(initialValue: existing?.outbound ?? TsubasaXConstants.groupDefault)
        _reject = State(initialValue: existing?.reject ?? false)
        _enabled = State(initialValue: existing?.enabled ?? true)
    }

    var body: some View {
        let targets = Array(appState.config.effectiveOutboundTags()).sorted()
        VStack(spacing: 0) {
            Form {
                Section("远程规则集（仅支持 .srs 与 sing-box JSON）") {
                    TextField("规则集标识（tag）", text: $tag, prompt: Text("例如：custom-ads"))
                        .disabled(existing != nil)
                    TextField("远程地址（HTTPS）", text: $url, prompt: Text("https://example.com/rules.srs"))
                    Picker("格式", selection: $format) {
                        ForEach(CustomRuleSetFormat.allCases) { item in
                            Text(item.displayTitle).tag(item)
                        }
                    }
                    Toggle("启用该规则集", isOn: $enabled)
                }

                Section("命中动作") {
                    Toggle("拒绝拦截（Reject）", isOn: $reject)
                    if !reject {
                        Picker("出站策略", selection: $outbound) {
                            ForEach(targets, id: \.self) { target in
                                Text(target).tag(target)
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
            .formStyle(.grouped)

            HStack {
                if existing != nil {
                    Button("删除规则集", role: .destructive) {
                        showDeleteConfirm = true
                    }
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(existing == nil ? "添加并同步" : "保存") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 470, height: 390)
        .confirmationDialog(
            "确认删除自定义规则集？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                guard let existing else { return }
                Task {
                    await appState.deleteCustomRuleSet(id: existing.id)
                    dismiss()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将同时移除本地缓存的规则集文件。")
        }
    }

    private func save() {
        let trimmedTag = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard CustomRuleSetConfig.isValidTag(trimmedTag) else {
            errorMessage = "标识仅允许字母、数字、点、下划线与连字符，不可与内置规则集重名"
            return
        }
        if appState.config.customRuleSets.contains(where: { $0.id != existing?.id && $0.tag == trimmedTag }) {
            errorMessage = "已存在相同标识的自定义规则集"
            return
        }
        let trimmedURL = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmedURL),
              parsed.scheme?.lowercased() == "https",
              let host = parsed.host,
              !host.isEmpty
        else {
            errorMessage = "请输入有效的 https:// 规则集地址"
            return
        }

        let item = CustomRuleSetConfig(
            id: existing?.id ?? UUID(),
            tag: trimmedTag,
            url: trimmedURL,
            format: format,
            outbound: reject ? TsubasaXConstants.outboundBlock : outbound,
            reject: reject,
            enabled: enabled
        )
        Task {
            if existing == nil {
                await appState.addCustomRuleSet(item)
            } else {
                await appState.updateCustomRuleSet(item)
            }
            dismiss()
        }
    }
}
