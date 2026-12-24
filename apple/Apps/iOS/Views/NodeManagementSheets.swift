import OroDesignSystem
import OroShared
import SwiftUI
import UIKit

struct NodeDetailSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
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
    @State private var via = ""
    @State private var clearVia = false
    @State private var isSubmitting = false
    @State private var copiedCounter = 0
    @State private var errorMessage: String?

    private let transports = ["udp", "auto", "tcp", "faketcp", "faketcp-auto"]

    init(node: TsubasaNode) {
        self.node = node
        _name = State(initialValue: node.name)
        _server = State(initialValue: node.server)
        _transport = State(initialValue: node.transport)
        _obfs = State(initialValue: node.obfs)
        _obfsPrefix = State(initialValue: node.obfsPrefix.isEmpty ? "tls" : node.obfsPrefix)
        _sni = State(initialValue: node.sni)
        _pin = State(initialValue: node.pin)
        _look = State(initialValue: node.look)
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
                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(OroPalette.danger(for: colorScheme))
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle(isEditable ? "编辑节点" : "节点详情")
            .navigationBarTitleDisplayMode(.inline)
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
                            isDisabled: !appState.isTunnelActive
                        )
                    }
                }
                .disabled(!appState.isTunnelActive)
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
        }
    }

    private var baseConfigSection: some View {
        Section {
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
        } header: {
            Text("基础配置")
        } footer: {
            if !isEditable {
                Text("该节点由订阅链接自动托管，参数将在订阅刷新时同步更新。")
            }
        }
    }

    private var advancedConfigSection: some View {
        Section("高级传输与伪装") {
            Toggle("启用流量混淆", isOn: $obfs)
                .disabled(!isEditable)
            if obfs {
                Picker("混淆前缀", selection: $obfsPrefix) {
                    Text("TLS 记录头").tag("tls")
                    Text("随机负载").tag("none")
                }
                .disabled(!isEditable)
            }
            TextField("SNI 域名", text: $sni)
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
                    via: via,
                    clearVia: clearVia
                )
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}

struct SubscriptionEditSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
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
                        Text(errorMessage)
                            .foregroundStyle(OroPalette.danger(for: colorScheme))
                            .font(.footnote)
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
            errorMessage = error.localizedDescription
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
            errorMessage = error.localizedDescription
        }
    }
}

struct CustomGroupEditorSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let existing: CustomGroupConfig?

    @State private var tag: String
    @State private var groupType: CustomGroupType
    @State private var selectedMembers: Set<String>
    @State private var interruptConnections: Bool
    @State private var errorMessage: String?

    init(existing: CustomGroupConfig?) {
        self.existing = existing
        _tag = State(initialValue: existing?.tag ?? "")
        _groupType = State(initialValue: existing?.groupType ?? .selector)
        _selectedMembers = State(initialValue: Set(existing?.outbounds ?? []))
        _interruptConnections = State(initialValue: existing?.interruptExistConnections ?? false)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("策略组定义") {
                    TextField("策略组名称（例如 流媒体 / 日本专线）", text: $tag)
                    Picker("策略类型", selection: $groupType) {
                        Text("手动选择").tag(CustomGroupType.selector)
                        Text("自动测速").tag(CustomGroupType.urltest)
                        Text("故障转移").tag(CustomGroupType.fallback)
                        Text("负载均衡").tag(CustomGroupType.loadbalance)
                    }
                    Toggle("切换时断开旧连接", isOn: $interruptConnections)
                }

                Section("包含成员（已选 \(selectedMembers.count)）") {
                    ForEach(candidateMembers, id: \.self) { member in
                        Button {
                            if selectedMembers.contains(member) {
                                selectedMembers.remove(member)
                            } else {
                                selectedMembers.insert(member)
                            }
                        } label: {
                            HStack {
                                Text(OutboundDisplayName.displayName(for: member))
                                    .foregroundStyle(.primary)
                                Spacer()
                                if selectedMembers.contains(member) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                        .fontWeight(.semibold)
                                }
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(OroPalette.danger(for: colorScheme))
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle(existing == nil ? "新建自定义策略组" : "编辑自定义策略组")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                selectedMembers = selectedMembers.intersection(candidateMembers)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "创建" : "保存") { saveGroup() }
                        .disabled(
                            tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedMembers.isEmpty
                        )
                }
            }
        }
    }

    private var candidateMembers: [String] {
        var list = appState.config.activeNodes.map(\.name)
        if !list.isEmpty {
            list.insert(contentsOf: [OroConstants.groupAuto, OroConstants.groupFallback], at: 0)
        }
        list.append(OroConstants.outboundDirect)
        return list
    }

    private func saveGroup() {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "策略组名称不能为空"
            return
        }
        let otherGroupTags = appState.config.customGroups
            .filter { $0.id != existing?.id }
            .map(\.tag)
        let existingTags = Set(otherGroupTags)
            .union(appState.config.nodes.map(\.name))
            .union(OroConstants.reservedOutboundTags)
        guard !existingTags.contains(trimmed) else {
            errorMessage = "策略组名称与现有节点或内置策略组冲突"
            return
        }
        let ordered = candidateMembers.filter { selectedMembers.contains($0) }
        guard !ordered.isEmpty else {
            errorMessage = "请至少选择一个有效成员"
            return
        }
        let group = CustomGroupConfig(
            id: existing?.id ?? UUID(),
            tag: trimmed,
            groupType: groupType,
            outbounds: ordered,
            defaultMember: groupType == .selector ? ordered.first : nil,
            interval: groupType == .selector ? nil : "5m",
            toleranceMS: groupType == .urltest ? 50 : nil,
            strategy: groupType == .loadbalance ? "round-robin" : nil,
            interruptExistConnections: interruptConnections
        )
        if existing == nil {
            appState.addCustomGroup(group)
        } else {
            appState.updateCustomGroup(group)
        }
        dismiss()
    }
}
