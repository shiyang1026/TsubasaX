import SwiftUI
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXShared

struct AddSubscriptionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState

    @State private var name = ""
    @State private var url = ""
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("订阅信息") {
                    TextField("名称", text: $name, prompt: Text("例如：主力机场"))
                    TextField("订阅地址", text: $url, prompt: Text("https://..."))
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
                Button("添加并拉取") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 440, height: 240)
    }

    private func submit() {
        let trimmed = url.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let parsed = URL(string: trimmed),
              let scheme = parsed.scheme?.lowercased(),
              scheme == "http" || scheme == "https"
        else {
            errorMessage = "请输入有效的 http 或 https 订阅地址"
            return
        }
        isSubmitting = true
        Task {
            await appState.addSubscription(name: name, url: trimmed)
            isSubmitting = false
            dismiss()
        }
    }
}

struct ImportURISheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState

    @State private var rawText = ""
    @State private var errorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导入 tsubasa:// 节点链接")
                .font(.headline)
            Text("支持单条或多行 tsubasa:// 链接，或 Base64 编码的订阅文本。")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $rawText)
                .font(.system(size: 12).monospaced())
                .frame(minHeight: 140)
                .overlay(
                    RoundedRectangle(cornerRadius: 6)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )

            if let errorMessage {
                TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
            }

            HStack {
                Button("粘贴剪贴板") {
                    if let text = NSPasteboard.general.string(forType: .string) {
                        rawText = text
                    }
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("导入") {
                    let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)
                    guard !trimmed.isEmpty else {
                        errorMessage = "请输入至少一条链接"
                        return
                    }
                    Task {
                        await appState.importRawText(trimmed)
                        dismiss()
                    }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 480)
    }
}

struct ManualNodeEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let existingNode: TsubasaNode?

    @State private var name = ""
    @State private var server = ""
    @State private var password = ""
    @State private var transport = "udp"
    @State private var obfs = false
    @State private var sni = ""
    @State private var pin = ""
    @State private var look = ""
    @State private var viaPassword = ""
    @State private var errorMessage: String?

    private let transports = ["udp", "tcp", "auto", "faketcp", "faketcp-auto"]

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("基础配置") {
                    TextField("节点名称", text: $name, prompt: Text("Tokyo-01"))
                    TextField("服务器地址", text: $server, prompt: Text("example.com:443"))
                    SecureField(
                        "密码",
                        text: $password,
                        prompt: Text(existingNode == nil ? "必填" : "留空保持不变")
                    )
                    Picker("传输方式", selection: $transport) {
                        ForEach(transports, id: \.self) { item in
                            Text(item.uppercased()).tag(item)
                        }
                    }
                }

                Section("高级选项") {
                    Toggle("启用混淆（Obfs）", isOn: $obfs)
                    TextField("SNI", text: $sni, prompt: Text("可选"))
                    TextField("TLS Pin（SHA-256）", text: $pin, prompt: Text("可选 64 位十六进制"))
                    TextField("伪装模式（look）", text: $look, prompt: Text("可选"))
                    SecureField("中继密钥（via）", text: $viaPassword, prompt: Text("可选"))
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
        .frame(width: 460, height: 420)
        .onAppear {
            if let existing = existingNode {
                name = existing.name
                server = existing.server
                transport = existing.transport
                obfs = existing.obfs
                sni = existing.sni
                pin = existing.pin
                look = existing.look
            }
        }
    }

    private func save() {
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = password.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVia = viaPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSNI = sni.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLook = look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanName = name.trimmingCharacters(in: .whitespacesAndNewlines)
        do {
            let normalizedServer = try TsubasaURIParser.normalizeHostPortStrict(cleanServer)
            let normalizedPin = try TsubasaURIParser.normalizeTLSPin(pin)
            if existingNode == nil, cleanPassword.isEmpty {
                errorMessage = "新建节点必须填写密码"
                return
            }
            let finalName = cleanName.isEmpty ? normalizedServer : cleanName
            let existingVia: String = if let existing = existingNode {
                appState.secretStore.getSecret(
                    account: TsubasaXKeychainStore.nodeViaPasswordAccount(nodeID: existing.id)
                ) ?? ""
            } else {
                ""
            }
            let hasExistingVia = !existingVia.isEmpty || !(existingNode?.derivedViaPSK.isEmpty ?? true)
            let effectiveVia = cleanVia.isEmpty ? (hasExistingVia ? "placeholder" : "") : cleanVia
            let existingObfsPrefix = existingNode?.obfsPrefix ?? ""
            let effectiveObfsPrefix = obfs ? (existingObfsPrefix.isEmpty ? "tls" : existingObfsPrefix) : ""
            let validationItem = ParsedTsubasaURI(
                name: finalName,
                server: normalizedServer,
                password: cleanPassword.isEmpty ? "placeholder" : cleanPassword,
                transport: transport,
                obfs: obfs,
                obfsPrefix: effectiveObfsPrefix,
                sni: cleanSNI,
                pin: normalizedPin,
                look: cleanLook,
                via: effectiveVia
            )
            _ = try CoreSSOTBridge.validateNode(validationItem, runtime: appState.ssotRuntime)

            let node = TsubasaNode(
                id: existingNode?.id ?? UUID(),
                name: finalName,
                server: normalizedServer,
                derivedPSK: existingNode?.derivedPSK ?? "",
                derivedViaPSK: existingNode?.derivedViaPSK ?? "",
                transport: transport,
                obfs: obfs,
                obfsPrefix: effectiveObfsPrefix,
                sni: cleanSNI,
                pin: normalizedPin,
                look: cleanLook,
                subscriptionID: existingNode?.subscriptionID,
                enabled: existingNode?.enabled ?? true
            )
            Task {
                await appState.saveManualNode(node, password: cleanPassword, viaPassword: cleanVia)
                dismiss()
            }
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
