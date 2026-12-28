import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct AddSubscriptionSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var url = ""
    @State private var cadence: SubscriptionCadence = .daily
    @State private var isSubmitting = false
    @State private var showScanner = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("订阅信息") {
                    TextField("名称（可选）", text: $name)
                    TextField("订阅地址（https://...）", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Picker("自动更新周期", selection: $cadence) {
                        Text("手动").tag(SubscriptionCadence.manual)
                        Text("每 6 小时").tag(SubscriptionCadence.every6Hours)
                        Text("每天").tag(SubscriptionCadence.daily)
                        Text("每周").tag(SubscriptionCadence.weekly)
                    }
                }

                Section("快捷填充") {
                    PasteButton(payloadType: String.self) { items in
                        if let raw = items.first {
                            fillScannedOrPasted(raw)
                        }
                    }
                    Button {
                        showScanner = true
                    } label: {
                        Label("扫描二维码填充", systemImage: "qrcode.viewfinder")
                    }
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("添加订阅链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        Task { await submit() }
                    }
                    .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { payload in
                    fillScannedOrPasted(payload)
                }
            }
        }
    }

    private func fillScannedOrPasted(_ payload: String) {
        let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
        if let parsedURL = URL(string: trimmed),
           let extracted = appState.extractTsubasaXSubscription(from: parsedURL)
        {
            url = extracted.url
            if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !extracted.name.isEmpty {
                name = extracted.name
            }
        } else {
            url = trimmed
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            try await appState.addSubscription(name: name, urlString: url, cadence: cadence)
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

struct ImportURISheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var uriText = ""
    @State private var isSubmitting = false
    @State private var showScanner = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("节点链接或订阅文本") {
                    TextEditor(text: $uriText)
                        .font(.footnote.monospaced())
                        .frame(minHeight: 120)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("快捷填充") {
                    PasteButton(payloadType: String.self) { items in
                        if let raw = items.first {
                            uriText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    Button {
                        showScanner = true
                    } label: {
                        Label("扫描二维码填充", systemImage: "qrcode.viewfinder")
                    }
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("粘贴节点链接")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("导入") {
                        Task { await submit() }
                    }
                    .disabled(uriText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { payload in
                    uriText = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            let summary = try await appState.importSmartPayload(uriText)
            appState.showToast(summary, style: .success)
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

struct AddManualNodeSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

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
    @State private var via = ""
    @State private var protocolDraft = ProtocolOptionsDraft()
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    private let transports = ["udp", "auto", "tcp", "faketcp", "faketcp-auto"]

    var body: some View {
        NavigationStack {
            Form {
                Section("基础配置") {
                    TextField("节点名称（可选）", text: $name)
                    TextField("服务器地址（主机:端口）", text: $server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("访问密码", text: $password)
                    Picker("传输方式", selection: $transport) {
                        ForEach(transports, id: \.self) { item in
                            Text(item.uppercased()).tag(item)
                        }
                    }
                }

                advancedConfigSection

                ProtocolOptionsDisclosureSection(
                    draft: $protocolDraft,
                    isNodeLevel: true,
                    isEditable: true
                )

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("手动填写节点")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task { await submit() }
                    }
                    .disabled(
                        server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || isSubmitting
                    )
                }
            }
        }
    }

    private var usesUDPTransport: Bool {
        transport == "udp" || transport == "auto" || transport == "faketcp-auto"
    }

    private var advancedConfigSection: some View {
        let lang = appState.config.settings.language
        let lookSummary = AppStrings.nodeLookSummary(look: look, sni: sni, language: lang)
        return Section("高级传输与伪装（可选）") {
            Toggle("启用流量混淆", isOn: $obfs)
            if obfs {
                Picker("混淆前缀", selection: $obfsPrefix) {
                    Text("自动（推荐）").tag("")
                    Text("无前缀（纯随机）").tag("none")
                    Text("TLS 记录头").tag("tls")
                }
                Text("自动模式：UDP 无前缀，FakeTCP 使用 TLS 记录头。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if obfsPrefix == "tls", usesUDPTransport {
                    TsubasaXInlineNoticeRow(
                        style: .warning,
                        message: "UDP 传输手动选择 TLS 记录头会附加 17 03 03 前缀，易暴露特征，建议改用“自动”。"
                    )
                }
            }
            TextField(
                "SNI 域名",
                text: $sni,
                prompt: look.isEmpty ? nil : Text(AppStrings.text(.nodeLookSNIPrompt, language: lang))
            )
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            TextField("TLS 证书 SHA-256 指纹", text: $pin)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            Picker("外层伪装", selection: $look) {
                Text("关闭").tag("")
                Text("QUIC").tag("quic")
                Text("TLS").tag("tls")
            }
            if !look.isEmpty {
                if let lookSummary {
                    Text(lookSummary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.secondary)
                }
                Text(AppStrings.text(.nodeLookSNIHint, language: lang))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Picker("握手指纹（hello）", selection: $hello) {
                    Text("默认").tag("")
                    Text("浏览器（browser）").tag("browser")
                }
            }
            SecureField("中继跳密码（可选）", text: $via)
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            let hasVia = !via.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let parsedAlso = try protocolDraft.parsedAlsoList(transport: transport, hasVia: hasVia)
            let parsedOptions = try protocolDraft.buildOptions(nodeContext: (look: look, hasVia: hasVia))
            try await appState.addManualNode(
                ManualNodeDraft(
                    name: name,
                    server: server,
                    password: password,
                    transport: transport,
                    obfs: obfs,
                    obfsPrefix: obfsPrefix,
                    sni: sni,
                    pin: pin,
                    look: look,
                    hello: look.isEmpty ? "" : hello,
                    via: via,
                    also: parsedAlso,
                    protocolOptions: parsedOptions
                )
            )
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}
