import AppKit
import SwiftUI
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXShared
import UniformTypeIdentifiers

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
    @State private var isDecodingQR = false

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("导入 tsubasa:// 节点链接")
                .font(.headline)
            Text("支持单条或多行 tsubasa:// 链接、Base64 订阅文本，或从剪贴板与本地图片识别二维码。")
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

            HStack(spacing: 8) {
                Button("粘贴文本") {
                    if let text = NSPasteboard.general.string(forType: .string) {
                        rawText = text
                        errorMessage = nil
                    } else {
                        errorMessage = "剪贴板中没有文本内容"
                    }
                }
                Button("剪贴板识码") {
                    scanQRFromPasteboard()
                }
                .disabled(isDecodingQR)
                Button("图片识码…") {
                    scanQRFromImageFile()
                }
                .disabled(isDecodingQR)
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
                .disabled(isDecodingQR)
            }
        }
        .padding(20)
        .frame(width: 540)
    }

    private func scanQRFromPasteboard() {
        guard let imageData = appState.pasteboardImageData() else {
            errorMessage = "剪贴板中没有可用的图片"
            return
        }
        decodeQRImageData(imageData)
    }

    private func scanQRFromImageFile() {
        let panel = NSOpenPanel()
        panel.title = "选择包含节点二维码的图片"
        panel.allowedContentTypes = [.image]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let fileURL = panel.url else { return }
        do {
            let data = try Data(contentsOf: fileURL)
            decodeQRImageData(data)
        } catch {
            errorMessage = "读取图片失败：\(error.localizedDescription)"
        }
    }

    private func decodeQRImageData(_ imageData: Data) {
        isDecodingQR = true
        errorMessage = nil
        Task {
            defer { isDecodingQR = false }
            do {
                let payloads = try await appState.decodeQRPayloads(from: imageData)
                let joined = payloads.joined(separator: "\n")
                if rawText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    rawText = joined
                } else {
                    rawText += "\n" + joined
                }
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct ManualNodeEditorSheet: View {
    private struct NodeLookOption: Hashable {
        let value: String
        let title: String
    }

    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let existingNode: TsubasaNode?

    @State private var name = ""
    @State private var server = ""
    @State private var password = ""
    @State private var transport = "udp"
    @State private var obfs = false
    @State private var obfsPrefix = ""
    @State private var sni = ""
    @State private var pin = ""
    @State private var look = ""
    @State private var hello = ""
    @State private var viaPassword = ""
    @State private var alsoText = ""
    @State private var protocolDraft = ProtocolOptionsDraft()
    @State private var isProtocolExpanded = false
    @State private var errorMessage: String?

    private let transports = ["udp", "tcp", "auto", "faketcp", "faketcp-auto"]
    private static let lookOptions = [
        NodeLookOption(value: "", title: "关闭"),
        NodeLookOption(value: "quic", title: "QUIC"),
        NodeLookOption(value: "tls", title: "TLS"),
    ]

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
                    if MacFakeTCPRequirement.isFakeTCPTransport(transport) {
                        let privilegedReady = appState.helperMode == .privilegedDaemon
                            || MacFakeTCPRequirement.isDaemonInstalled(appState.daemonState)
                        TsubasaXInlineNoticeRow(
                            style: .warning,
                            message: MacFakeTCPRequirement.editorNotice(
                                language: appState.config.settings.language,
                                privilegedReady: privilegedReady
                            )
                        )
                    }
                }

                advancedConfigSection

                Section {
                    DisclosureGroup("高级协议参数（覆写全局）", isExpanded: $isProtocolExpanded) {
                        MacProtocolOptionsFields(
                            draft: $protocolDraft,
                            alsoText: $alsoText,
                            allowsAlso: allowsAlsoInput
                        )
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
        .frame(width: 480, height: 500)
        .onAppear {
            if let existing = existingNode {
                name = existing.name
                server = existing.server
                transport = existing.transport
                obfs = existing.obfs
                let normalizedPrefix = existing.obfsPrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                obfsPrefix = ["", "none", "tls"].contains(normalizedPrefix) ? normalizedPrefix : ""
                sni = existing.sni
                pin = existing.pin
                look = existing.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                hello = existing.hello.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                alsoText = existing.also.joined(separator: ",")
                protocolDraft = ProtocolOptionsDraft(options: existing.protocolOptions)
            }
        }
    }

    private var usesUDPTransport: Bool {
        let normalized = transport.lowercased()
        return normalized == "udp" || normalized == "auto" || normalized == "faketcp-auto"
    }

    private var advancedConfigSection: some View {
        let lang = appState.config.settings.language
        let lookSummary = AppStrings.nodeLookSummary(look: look, sni: sni, language: lang)
        let sniPrompt = look.isEmpty ? "可选" : AppStrings.text(.nodeLookSNIPrompt, language: lang)
        return Section("高级传输与伪装") {
            Toggle("启用流量混淆", isOn: $obfs)
            if obfs {
                Picker("混淆前缀", selection: $obfsPrefix) {
                    Text("自动（推荐）").tag("")
                    Text("无前缀（纯随机）").tag("none")
                    Text("TLS 记录头").tag("tls")
                }
                Text("自动模式：UDP 无前缀，FakeTCP 使用 TLS 记录头。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                if obfsPrefix == "tls", usesUDPTransport {
                    TsubasaXInlineNoticeRow(
                        style: .warning,
                        message: "UDP 传输手动选择 TLS 记录头会附加 17 03 03 前缀，易暴露特征，建议改用“自动”。"
                    )
                }
            }
            TextField("SNI", text: $sni, prompt: Text(sniPrompt))
            TextField("TLS Pin（SHA-256）", text: $pin, prompt: Text("可选 64 位十六进制"))
            Picker("外层伪装", selection: $look) {
                ForEach(lookPickerOptions, id: \.value) { option in
                    Text(option.title).tag(option.value)
                }
            }
            if !look.isEmpty {
                if let lookSummary {
                    Text(lookSummary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(AppStrings.text(.nodeLookSNIHint, language: lang))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Picker("握手指纹（hello）", selection: $hello) {
                    Text("默认").tag("")
                    Text("浏览器（browser）").tag("browser")
                }
            }
            SecureField("中继密钥（via）", text: $viaPassword, prompt: Text("可选"))
        }
    }

    // Per core-proto #18, `also` is only valid for UDP / FakeTCP-Auto without relay `via`.
    private var allowsAlsoInput: Bool {
        let normalizedTransport = transport.lowercased()
        let hasVia = !viaPassword.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !(existingNode?.derivedViaPSK.isEmpty ?? true)
        return (normalizedTransport == "udp" || normalizedTransport == "faketcp-auto") && !hasVia
    }

    // Keeps an unrecognized legacy look value selectable so opening the editor never silently rewrites it.
    private var lookPickerOptions: [NodeLookOption] {
        if Self.lookOptions.contains(where: { $0.value == look }) {
            return Self.lookOptions
        }
        return Self.lookOptions + [NodeLookOption(value: look, title: look)]
    }

    private func save() {
        let cleanServer = server.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPassword = password.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanVia = viaPassword.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanSNI = sni.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanLook = look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanHello = cleanLook.isEmpty ? "" : hello.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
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
            let effectiveObfsPrefix = obfs ? obfsPrefix : ""
            let parsedAlso: [String] = if allowsAlsoInput {
                alsoText
                    .split(separator: ",")
                    .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                    .filter { !$0.isEmpty }
            } else {
                []
            }
            let protocolOverrides = try protocolDraft.buildOptions()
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
                hello: cleanHello,
                ip: existingNode?.ip ?? "",
                via: effectiveVia,
                also: parsedAlso.joined(separator: ",")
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
                hello: cleanHello,
                ip: existingNode?.ip ?? "",
                also: parsedAlso,
                protocolOptions: protocolOverrides,
                subscriptionID: existingNode?.subscriptionID,
                enabled: existingNode?.enabled ?? true
            )
            Task {
                await appState.saveManualNode(node, password: cleanPassword, viaPassword: cleanVia)
                dismiss()
            }
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}
