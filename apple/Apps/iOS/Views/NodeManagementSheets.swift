import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared
import UIKit

struct NodeDetailSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let node: TsubasaNode

    @State private var name: String
    @State private var server: String
    @State private var password = ""
    @State private var transport: String
    @State private var obfs: Bool
    @State private var obfsPrefix: String
    @State private var sni: String
    @State private var pin: String
    @State private var look: String
    @State private var hello: String
    @State private var via = ""
    @State private var clearVia = false
    @State private var protocolDraft: ProtocolOptionsDraft
    @State private var isSubmitting = false
    @State private var copiedCounter = 0
    @State private var qrPayload: String?
    @State private var errorMessage: String?

    private let transports = ["udp", "auto", "tcp", "faketcp", "faketcp-auto"]

    init(node: TsubasaNode) {
        self.node = node
        _name = State(initialValue: node.name)
        _server = State(initialValue: node.server)
        _transport = State(initialValue: node.transport)
        _obfs = State(initialValue: node.obfs)
        let normalizedPrefix = node.obfsPrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        _obfsPrefix = State(initialValue: ["", "none", "tls"].contains(normalizedPrefix) ? normalizedPrefix : "")
        _sni = State(initialValue: node.sni)
        _pin = State(initialValue: node.pin)
        _look = State(initialValue: node.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        _hello = State(initialValue: node.hello.trimmingCharacters(in: .whitespacesAndNewlines).lowercased())
        _protocolDraft = State(initialValue: ProtocolOptionsDraft(options: node.protocolOptions, also: node.also))
    }

    private var isEditable: Bool {
        node.subscriptionID == nil
    }

    var body: some View {
        NavigationStack {
            Form {
                statusAndActionsSection
                baseConfigSection
                advancedConfigSection
                ProtocolOptionsDisclosureSection(
                    draft: $protocolDraft,
                    isNodeLevel: true,
                    isEditable: isEditable
                )
                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle(isEditable ? "编辑节点" : "节点详情")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: qrSheetPresentedBinding) {
                if let qrPayload {
                    NodeQRCodeSheet(
                        nodeName: node.name,
                        server: node.server,
                        uri: qrPayload
                    )
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button(isEditable ? "取消" : "关闭") { dismiss() }
                }
                if isEditable {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("保存") {
                            Task { await saveChanges() }
                        }
                        .disabled(server.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                    }
                }
            }
        }
    }
}

extension NodeDetailSheet {
    private var currentNodeEnabled: Bool {
        appState.config.nodes.first(where: { $0.id == node.id })?.enabled ?? node.enabled
    }

    private var statusAndActionsSection: some View {
        Section("节点状态与操作") {
            Toggle("启用该节点", isOn: enabledBinding)

            if currentNodeEnabled {
                Button {
                    Task { await appState.testNodeDelay(tag: node.name) }
                } label: {
                    HStack {
                        Label("测试节点延迟", systemImage: "speedometer")
                        Spacer()
                        LatencyBadgeView(
                            delayMS: appState.telemetry.nodeDelays[node.name],
                            isTesting: appState.telemetry.testingNodeTags.contains(node.name),
                            isDisabled: appState.isTransitioning
                        )
                    }
                }
                .disabled(appState.isTransitioning)
            }

            Button {
                if let uri = appState.exportNodeURI(id: node.id) {
                    UIPasteboard.general.string = uri
                    copiedCounter += 1
                } else {
                    errorMessage = "当前节点未在系统钥匙串中找到密码，无法生成分享链接"
                }
            } label: {
                Label(
                    copiedCounter > 0 ? "已复制分享链接" : "复制节点分享链接",
                    systemImage: copiedCounter > 0 ? "checkmark.circle.fill" : "doc.on.doc"
                )
            }
            .sensoryFeedback(.success, trigger: copiedCounter)

            Button {
                if let uri = appState.exportNodeURI(id: node.id) {
                    errorMessage = nil
                    qrPayload = uri
                } else {
                    errorMessage = "当前节点未在系统钥匙串中找到密码，无法生成分享二维码"
                }
            } label: {
                Label("显示分享二维码", systemImage: "qrcode")
            }
        }
    }

    private var qrSheetPresentedBinding: Binding<Bool> {
        Binding(
            get: { qrPayload != nil },
            set: { presented in
                if !presented {
                    qrPayload = nil
                }
            }
        )
    }

    private var baseConfigSection: some View {
        Section(isEditable ? "基础配置" : "基础配置 · 订阅只读") {
            TextField("节点名称", text: $name)
                .disabled(!isEditable)
            TextField("服务器地址（主机:端口）", text: $server)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(!isEditable)
            if isEditable {
                SecureField("新密码（留空保持不变）", text: $password)
            }
            Picker("传输方式", selection: $transport) {
                ForEach(transports, id: \.self) { item in
                    Text(item.uppercased()).tag(item)
                }
            }
            .disabled(!isEditable)
        }
    }

    private var usesUDPTransport: Bool {
        transport == "udp" || transport == "auto" || transport == "faketcp-auto"
    }

    private var advancedConfigSection: some View {
        let lang = appState.config.settings.language
        let lookSummary = AppStrings.nodeLookSummary(look: look, sni: sni, language: lang)
        return Section("高级传输与伪装") {
            Toggle("启用流量混淆", isOn: $obfs)
                .disabled(!isEditable)
            if obfs {
                Picker("混淆前缀", selection: $obfsPrefix) {
                    Text("自动（推荐）").tag("")
                    Text("无前缀（纯随机）").tag("none")
                    Text("TLS 记录头").tag("tls")
                }
                .disabled(!isEditable)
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
            .disabled(!isEditable)
            TextField("TLS 证书 SHA-256 指纹", text: $pin)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .disabled(!isEditable)
            Picker("外层伪装", selection: $look) {
                Text("关闭").tag("")
                Text("QUIC").tag("quic")
                Text("TLS").tag("tls")
            }
            .disabled(!isEditable)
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
                .disabled(!isEditable)
            }
            if isEditable {
                SecureField("中继跳密码（留空保持不变）", text: $via)
                    .disabled(clearVia)
                if !node.derivedViaPSK.isEmpty {
                    Toggle("清除已保存的中继跳密码", isOn: $clearVia)
                }
            }
        }
    }

    private var enabledBinding: Binding<Bool> {
        Binding(
            get: { appState.config.nodes.first(where: { $0.id == node.id })?.enabled ?? node.enabled },
            set: { newValue in
                appState.setNodeEnabled(id: node.id, enabled: newValue)
            }
        )
    }

    private func saveChanges() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            let hasVia = (!clearVia && !node.derivedViaPSK.isEmpty)
                || !via.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            let parsedAlso = try protocolDraft.parsedAlsoList(transport: transport, hasVia: hasVia)
            let parsedOptions = try protocolDraft.buildOptions(nodeContext: (look: look, hasVia: hasVia))
            try await appState.updateManualNode(
                id: node.id,
                draft: ManualNodeDraft(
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
                    protocolOptions: parsedOptions,
                    clearVia: clearVia
                )
            )
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

struct SubscriptionEditSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let subscription: SubscriptionSource

    @State private var name: String
    @State private var url: String
    @State private var cadence: SubscriptionCadence
    @State private var enabled: Bool
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    init(subscription: SubscriptionSource) {
        self.subscription = subscription
        _name = State(initialValue: subscription.name)
        _url = State(initialValue: subscription.url)
        _cadence = State(initialValue: subscription.cadence)
        _enabled = State(initialValue: subscription.enabled)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("订阅配置") {
                    TextField("名称", text: $name)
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
                    Toggle("启用该订阅", isOn: $enabled)
                }

                Section {
                    Button {
                        Task { await triggerRefresh() }
                    } label: {
                        Label("立即拉取并同步节点", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .disabled(isSubmitting)
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("编辑订阅")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("保存") {
                        Task { await save() }
                    }
                    .disabled(url.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                }
            }
        }
    }

    private func save() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            try await appState.updateSubscription(
                id: subscription.id,
                draft: SubscriptionUpdateDraft(
                    name: name,
                    urlString: url,
                    cadence: cadence,
                    enabled: enabled
                )
            )
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }

    private func triggerRefresh() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            try await appState.updateSubscription(
                id: subscription.id,
                draft: SubscriptionUpdateDraft(
                    name: name,
                    urlString: url,
                    cadence: cadence,
                    enabled: enabled
                ),
                forceRefresh: true
            )
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}
