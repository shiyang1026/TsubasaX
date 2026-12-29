import SwiftUI
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXShared
import UIKit

enum IOSMeshNameDefaults {
    @MainActor
    static func defaultDeviceName() -> String {
        let fallback = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        return MeshNodeNameValidator.defaultDeviceName(from: UIDevice.current.name, fallback: fallback)
    }
}

struct IOSMeshNodeNameInputGroup: View {
    let label: String
    @Binding var name: String
    let allowEmpty: Bool
    let fallback: String
    let language: AppLanguage
    var serverSuggestion: String?

    @State private var suggestionAppliedTick = 0

    private var trimmed: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var validationError: MeshNodeNameError? {
        if allowEmpty, trimmed.isEmpty {
            return nil
        }
        return MeshNodeNameValidator.validate(trimmed)
    }

    private var activeSuggestion: String? {
        if let serverSuggestion, !serverSuggestion.isEmpty, serverSuggestion != trimmed {
            return serverSuggestion
        }
        guard validationError != nil, !trimmed.isEmpty else { return nil }
        let normalized = MeshNodeNameValidator.normalize(trimmed, fallback: fallback)
        return normalized != trimmed ? normalized : nil
    }

    var body: some View {
        TextField(label, text: $name)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()

        Text(AppStrings.text(.meshNameRuleHint, language: language))
            .font(.caption)
            .foregroundStyle(.secondary)

        if let error = validationError, !trimmed.isEmpty || !allowEmpty {
            TsubasaXInlineNoticeRow(style: .warning, message: error.localizedDescription)
        }

        if let suggestion = activeSuggestion {
            Button {
                name = suggestion
                suggestionAppliedTick += 1
            } label: {
                Label(
                    "\(AppStrings.text(.meshNameApplySuggestion, language: language))：\(suggestion)",
                    systemImage: "wand.and.stars"
                )
                .font(.caption.weight(.medium))
            }
            .sensoryFeedback(.selection, trigger: suggestionAppliedTick)
        }
    }
}

struct IOSMeshEditNodeSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let node: MeshNodeView

    @State private var name: String
    @State private var behindText: String
    @State private var allowExit: Bool
    @State private var allowRelay: Bool
    @State private var ownerKey = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var serverSuggestion: String?

    init(node: MeshNodeView) {
        self.node = node
        _name = State(initialValue: node.name)
        _behindText = State(initialValue: node.behind.joined(separator: ", "))
        _allowExit = State(initialValue: node.isExitCapable)
        _allowRelay = State(initialValue: node.isRelayCapable)
    }

    private var trimmedName: String {
        name.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isNameValid: Bool {
        MeshNodeNameValidator.isValid(trimmedName)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("设备名称") {
                    IOSMeshNodeNameInputGroup(
                        label: "设备名称",
                        name: $name,
                        allowEmpty: false,
                        fallback: node.name,
                        language: appState.config.settings.language,
                        serverSuggestion: serverSuggestion
                    )
                }

                Section {
                    Toggle("允许作为代理出口", isOn: $allowExit)
                    Toggle("允许作为中转节点", isOn: $allowRelay)
                } header: {
                    Text("设备能力")
                }

                Section {
                    TextField("后方局域网网段（逗号分隔）", text: $behindText)
                        .font(.subheadline.monospaced())
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                } header: {
                    Text("后方子网路由")
                } footer: {
                    Text("例如 192.168.1.0/24，多个网段使用英文逗号分隔。")
                }

                Section("高权限认证") {
                    SecureField("所有者密钥（变更高权限时填写）", text: $ownerKey)
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("编辑设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSubmitting ? "保存中…" : "保存") {
                        Task { await save() }
                    }
                    .disabled(isSubmitting || !isNameValid)
                }
            }
        }
    }

    private func save() async {
        guard isNameValid else { return }
        isSubmitting = true
        errorMessage = nil
        serverSuggestion = nil
        defer { isSubmitting = false }
        var caps = node.canTokens
        if allowExit { caps.insert("exit") } else { caps.remove("exit") }
        if allowRelay { caps.insert("relay") } else { caps.remove("relay") }
        let behindList = behindText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cleanKey = ownerKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = MeshChangeRequest(
            who: node.id,
            name: trimmedName,
            can: caps.sorted().joined(separator: ","),
            behind: behindList,
            ownerKey: cleanKey.isEmpty ? nil : cleanKey
        )
        do {
            try await appState.updateMeshNode(req)
            dismiss()
        } catch let meshErr as MeshControlClientError {
            serverSuggestion = meshErr.suggestedNodeName
            errorMessage = TsubasaXLogging.redactText(meshErr.localizedDescription)
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

struct IOSMeshRevokeSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let node: MeshNodeView

    @State private var ownerKey = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("吊销「\(node.name)」") {
                    TsubasaXInlineNoticeRow(
                        style: .warning,
                        message: "吊销后将立即断开该设备与网络内所有节点的连接，此操作不可撤销。"
                    )
                    SecureField("所有者密钥（可选）", text: $ownerKey)
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("吊销设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSubmitting ? "吊销中…" : "确认吊销", role: .destructive) {
                        Task { await submit() }
                    }
                    .disabled(isSubmitting)
                }
            }
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            try await appState.revokeMeshMember(who: node.id, ownerKey: ownerKey)
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}
