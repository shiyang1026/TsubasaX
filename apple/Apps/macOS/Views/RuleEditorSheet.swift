import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct RuleEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let existingRule: UserRule?
    let initialKind: RuleMatcherKind
    let initialPattern: String

    @State private var kind: RuleMatcherKind = .domainSuffix
    @State private var pattern = ""
    @State private var outbound = TsubasaXConstants.groupDefault
    @State private var reject = false
    @State private var note = ""
    @State private var errorMessage: String?

    var body: some View {
        let targets = Array(appState.config.effectiveOutboundTags()).sorted()
        VStack(spacing: 0) {
            Form {
                Section("匹配条件") {
                    Picker("类型", selection: $kind) {
                        ForEach(RuleMatcherKind.allCases) { item in
                            Text(item.desktopChineseLabel).tag(item)
                        }
                    }
                    TextField("匹配值", text: $pattern, prompt: Text(placeholder(for: kind)))
                    TextField("备注", text: $note, prompt: Text("可选"))
                }

                Section("命中动作") {
                    Toggle("拒绝拦截（Reject）", isOn: $reject)
                    if !reject {
                        Picker("出站策略", selection: $outbound) {
                            ForEach(targets, id: \.self) { tag in
                                Text(tag).tag(tag)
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
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { save() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 440, height: 340)
        .onAppear {
            if let existing = existingRule {
                kind = existing.kind
                pattern = existing.pattern
                outbound = existing.outbound
                reject = existing.reject
                note = existing.note
            } else {
                kind = initialKind
                pattern = initialPattern
            }
        }
    }

    private func placeholder(for kind: RuleMatcherKind) -> String {
        switch kind {
        case .domainSuffix: return "example.com"
        case .domain: return "api.example.com"
        case .domainKeyword: return "openai"
        case .domainRegex: return "^.*\\.example\\.com$"
        case .ipCIDR: return "10.0.0.0/8"
        case .processName: return "Cursor"
        }
    }

    private func save() {
        let clean = pattern.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty else {
            errorMessage = "匹配值不能为空"
            return
        }
        let rule = UserRule(
            id: existingRule?.id ?? UUID(),
            kind: kind,
            pattern: clean,
            outbound: outbound,
            reject: reject,
            enabled: existingRule?.enabled ?? true,
            note: note.trimmingCharacters(in: .whitespacesAndNewlines)
        )
        Task {
            if existingRule != nil {
                await appState.updateUserRule(rule)
            } else {
                await appState.addUserRule(rule)
            }
            dismiss()
        }
    }
}

extension RuleMatcherKind {
    var desktopChineseLabel: String {
        switch self {
        case .processName: return "应用进程"
        case .domainSuffix: return "域名后缀"
        case .domain: return "完整域名"
        case .domainKeyword: return "关键词"
        case .domainRegex: return "正则"
        case .ipCIDR: return "IP 网段"
        }
    }
}
