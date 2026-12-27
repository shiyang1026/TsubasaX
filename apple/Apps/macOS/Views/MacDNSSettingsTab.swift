import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct DNSAndCoreSettingsTab: View {
    private enum Field: Hashable {
        case remoteServer
        case directServer
        case bootstrap
    }

    @Bindable var appState: MacAppState
    @State private var remoteServerText = ""
    @State private var directServerText = ""
    @State private var bootstrapText = ""
    @State private var protocolDraft = ProtocolOptionsDraft()
    @State private var isAdvancedProtocolExpanded = false
    @State private var fieldErrors: [Field: String] = [:]
    @State private var protocolError: String?
    @FocusState private var focusedField: Field?

    var body: some View {
        Form {
            Section("DNS 解析") {
                Toggle(
                    "启用 FakeIP 加速",
                    isOn: Binding(
                        get: { !appState.config.settings.dns.disableFakeIP },
                        set: { enabled in
                            appState.config.settings.dns.disableFakeIP = !enabled
                            appState.persistConfig()
                            Task { await appState.reloadRunningCoreIfNeeded() }
                        }
                    )
                )

                Toggle("启用 IPv6 解析", isOn: $appState.config.settings.dns.enableIPv6)
                    .onChange(of: appState.config.settings.dns.enableIPv6) {
                        appState.persistConfig()
                        Task { await appState.reapplyInboundSettingsIfActive() }
                    }
            }

            Section("远程 DNS（经代理）") {
                Picker("协议", selection: $appState.config.settings.dns.remoteProtocol) {
                    ForEach(RemoteDNSProtocol.allCases) { proto in
                        Text(proto.displayName).tag(proto)
                    }
                }
                .onChange(of: appState.config.settings.dns.remoteProtocol) {
                    appState.persistConfig()
                    Task { await appState.reloadRunningCoreIfNeeded() }
                }

                serverField("服务器", text: $remoteServerText, prompt: "1.1.1.1", field: .remoteServer)
            }

            Section("直连 DNS") {
                Picker("协议", selection: $appState.config.settings.dns.directProtocol) {
                    ForEach(DirectDNSProtocol.allCases) { proto in
                        Text(proto.displayName).tag(proto)
                    }
                }
                .onChange(of: appState.config.settings.dns.directProtocol) { _, newProto in
                    if newProto == .local {
                        fieldErrors.removeValue(forKey: .directServer)
                    }
                    appState.persistConfig()
                    Task { await appState.reloadRunningCoreIfNeeded() }
                }

                if appState.config.settings.dns.directProtocol != .local {
                    serverField("服务器", text: $directServerText, prompt: "223.5.5.5", field: .directServer)
                }

                serverField("Bootstrap IP", text: $bootstrapText, prompt: "留空使用系统解析", field: .bootstrap)

                if let errorMessage = activeErrorMessage {
                    TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                }
            }

            Section("高级协议参数") {
                DisclosureGroup("全局默认协议参数（默认零配置）", isExpanded: $isAdvancedProtocolExpanded) {
                    MacProtocolOptionsFields(draft: $protocolDraft)
                    HStack {
                        Button("重置为默认") {
                            protocolDraft = ProtocolOptionsDraft()
                            applyProtocolDefaults()
                        }
                        Spacer()
                        Button("应用协议参数") {
                            applyProtocolDefaults()
                        }
                        .buttonStyle(.borderedProminent)
                    }
                    .padding(.top, 4)
                }
            }

            Section("维护") {
                Picker("日志级别", selection: $appState.config.settings.logLevel) {
                    Text("警告").tag("warn")
                    Text("信息").tag("info")
                    Text("错误").tag("error")
                    Text("调试").tag("debug")
                }
                .onChange(of: appState.config.settings.logLevel) {
                    appState.persistConfig()
                    Task { await appState.reloadRunningCoreIfNeeded() }
                }

                Picker("规则集自动更新", selection: $appState.config.settings.rulesetCadence) {
                    Text("每周").tag(RulesetCadence.weekly)
                    Text("每日").tag(RulesetCadence.daily)
                    Text("仅手动").tag(RulesetCadence.manual)
                }
                .onChange(of: appState.config.settings.rulesetCadence) {
                    appState.persistConfig()
                }

                HStack {
                    Text("网络与诊断")
                    Spacer()
                    Button("修复网络") {
                        Task { await appState.repairNetwork() }
                    }
                    Button("导出诊断包…") {
                        appState.exportDiagnosticBundle()
                    }
                }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text(AppStrings.text(.settingsMetricsEndpoint, language: appState.config.settings.language))
                        if let endpoint = appState.controlClient?.metricsEndpointURLString, appState.isActive {
                            Text(endpoint)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                        } else {
                            Text("启动代理后可用，访问需携带当前本地会话 Bearer Token")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    Button("复制地址") {
                        if let endpoint = appState.controlClient?.metricsEndpointURLString {
                            appState.copyText(endpoint, toastMessage: "已复制本地指标端点地址（需携带本地会话 Token）")
                        }
                    }
                    .disabled(!appState.isActive || appState.controlClient == nil)
                }
            }
        }
        .macSettingsForm()
        .onAppear(perform: loadFields)
        .onDisappear(perform: commitAllFields)
        .onChange(of: focusedField) { previous, _ in
            if let previous {
                commitSingleField(previous)
            }
        }
    }

    private var activeErrorMessage: String? {
        fieldErrors[.remoteServer]
            ?? fieldErrors[.directServer]
            ?? fieldErrors[.bootstrap]
            ?? protocolError
    }

    private func serverField(
        _ title: String,
        text: Binding<String>,
        prompt: String,
        field: Field
    ) -> some View {
        LabeledContent(title) {
            TextField("", text: text, prompt: Text(prompt))
                .textFieldStyle(.roundedBorder)
                .multilineTextAlignment(.trailing)
                .font(.system(size: 12, design: .monospaced))
                .frame(width: 180)
                .focused($focusedField, equals: field)
                .onSubmit { commitSingleField(field) }
        }
    }

    private func loadFields() {
        let dns = appState.config.settings.dns
        remoteServerText = dns.remoteServer
        directServerText = dns.directServer
        bootstrapText = dns.bootstrapServer
        protocolDraft = ProtocolOptionsDraft(options: appState.config.settings.protocolDefaults)
        fieldErrors = [:]
        protocolError = nil
    }

    private func applyProtocolDefaults() {
        do {
            let built = try protocolDraft.buildOptions()
            protocolError = nil
            guard built != appState.config.settings.protocolDefaults else { return }
            appState.config.settings.protocolDefaults = built
            appState.persistConfig()
            appState.showToast("高级协议默认参数已保存", style: .success)
            Task { await appState.reloadRunningCoreIfNeeded() }
        } catch {
            protocolError = error.localizedDescription
        }
    }

    private func commitSingleField(_ field: Field) {
        var dns = appState.config.settings.dns
        validateAndApply(field, into: &dns)
        persistDNSIfChanged(dns)
    }

    private func commitAllFields() {
        var dns = appState.config.settings.dns
        validateAndApply(.remoteServer, into: &dns)
        if dns.directProtocol != .local {
            validateAndApply(.directServer, into: &dns)
        }
        validateAndApply(.bootstrap, into: &dns)
        persistDNSIfChanged(dns)
    }

    private func validateAndApply(_ field: Field, into dns: inout DNSSettings) {
        do {
            switch field {
            case .remoteServer:
                dns.remoteServer = try DesktopDNSInputValidator.normalizeServerHost(remoteServerText)
            case .directServer:
                guard dns.directProtocol != .local else {
                    fieldErrors.removeValue(forKey: .directServer)
                    return
                }
                dns.directServer = try DesktopDNSInputValidator.normalizeServerHost(directServerText)
            case .bootstrap:
                dns.bootstrapServer = try DesktopDNSInputValidator.normalizeBootstrapIP(bootstrapText)
            }
            fieldErrors.removeValue(forKey: field)
        } catch {
            fieldErrors[field] = error.localizedDescription
        }
    }

    private func persistDNSIfChanged(_ dns: DNSSettings) {
        guard dns != appState.config.settings.dns else { return }
        appState.config.settings.dns = dns
        appState.persistConfig()
        appState.recordAppLog(level: "info", message: "DNS 设置已更新", event: "dns_settings_updated")
        Task { await appState.reloadRunningCoreIfNeeded() }
    }
}

extension RemoteDNSProtocol {
    var displayName: String {
        switch self {
        case .doh: return "DoH"
        case .dot: return "DoT"
        case .doq: return "DoQ"
        }
    }
}

extension DirectDNSProtocol {
    var displayName: String {
        switch self {
        case .doh: return "DoH"
        case .dot: return "DoT"
        case .udp: return "UDP"
        case .local: return "系统 DNS"
        }
    }
}
