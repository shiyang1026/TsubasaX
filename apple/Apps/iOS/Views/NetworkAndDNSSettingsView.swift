import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct NetworkAndDNSSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var remoteServer = ""
    @State private var directServer = ""
    @State private var bootstrapServer = ""
    @State private var urlTestURL = ""
    @State private var protocolDraft = ProtocolOptionsDraft()
    @State private var didLoad = false
    @State private var errorMessage: String?

    private let logLevels = ["debug", "info", "warn", "error"]

    var body: some View {
        Form {
            Section("DNS") {
                Toggle("FakeIP", isOn: fakeIPBinding)
                Toggle("IPv6", isOn: ipv6Binding)

                Picker("远程协议", selection: remoteProtocolBinding) {
                    Text("DoH").tag(RemoteDNSProtocol.doh)
                    Text("DoT").tag(RemoteDNSProtocol.dot)
                    Text("DoQ").tag(RemoteDNSProtocol.doq)
                }

                Picker("直连协议", selection: directProtocolBinding) {
                    Text("DoH").tag(DirectDNSProtocol.doh)
                    Text("DoT").tag(DirectDNSProtocol.dot)
                    Text("UDP").tag(DirectDNSProtocol.udp)
                    Text("系统").tag(DirectDNSProtocol.local)
                }

                TextField("远程服务器", text: $remoteServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("直连服务器", text: $directServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Bootstrap IP（可选）", text: $bootstrapServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            }

            Section("虚拟网卡") {
                Picker("协议栈", selection: tunStackBinding) {
                    Text("System").tag(IOSTUNStack.system)
                    Text("gVisor").tag(IOSTUNStack.gvisor)
                }

                Toggle("保守 MTU（1280）", isOn: conservativeMTUBinding)
                Toggle("接管全部流量", isOn: includeAllNetworksBinding)

                if appState.config.settings.mobileNetwork.includeAllNetworks {
                    Toggle("放行局域网", isOn: excludeLocalNetworksBinding)
                    Toggle("放行 APNs", isOn: excludeAPNsBinding)
                }
            }

            Section("测速与日志") {
                TextField("测速地址", text: $urlTestURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)

                Picker("日志级别", selection: logLevelBinding) {
                    ForEach(logLevels, id: \.self) { lvl in
                        Text(lvl.uppercased()).tag(lvl)
                    }
                }
            }

            ProtocolOptionsDisclosureSection(
                draft: $protocolDraft,
                isNodeLevel: false,
                isEditable: true
            )

            if let errorMessage {
                Section {
                    TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                }
            }

            Section {
                Button("恢复默认参数") {
                    let defaultDNS = DNSSettings()
                    var defaultMobile = MobileNetworkSettings()
                    defaultMobile.onDemandEnabled = appState.config.settings.mobileNetwork.onDemandEnabled
                    remoteServer = defaultDNS.remoteServer
                    directServer = defaultDNS.directServer
                    bootstrapServer = defaultDNS.bootstrapServer
                    urlTestURL = TsubasaXConstants.defaultURLTest
                    protocolDraft = ProtocolOptionsDraft()
                    errorMessage = nil
                    appState.config.settings.dns = defaultDNS
                    appState.config.settings.mobileNetwork = defaultMobile
                    appState.config.settings.urlTestURL = TsubasaXConstants.defaultURLTest
                    appState.config.settings.logLevel = AppSettings.defaultLogLevel
                    appState.config.settings.protocolDefaults = nil
                    appState.saveConfig(requiresReconnect: true)
                }
            }
        }
        .navigationTitle("DNS 与高级网络")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear {
            guard !didLoad else { return }
            didLoad = true
            remoteServer = appState.config.settings.dns.remoteServer
            directServer = appState.config.settings.dns.directServer
            bootstrapServer = appState.config.settings.dns.bootstrapServer
            urlTestURL = appState.config.settings.urlTestURL
            protocolDraft = ProtocolOptionsDraft(options: appState.config.settings.protocolDefaults)
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
            }
        }
    }

    private func save() {
        let trimmedRemote = remoteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRemote.isEmpty, !isValidHostOrIP(trimmedRemote) {
            errorMessage = "远程 DNS 格式无效"
            return
        }
        let trimmedDirect = directServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDirect.isEmpty, !isValidHostOrIP(trimmedDirect) {
            errorMessage = "直连 DNS 格式无效"
            return
        }
        let trimmedBootstrap = bootstrapServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBootstrap.isEmpty,
           !IPv4CIDR.isIPv4Literal(trimmedBootstrap),
           !IPv4CIDR.isIPv6Literal(trimmedBootstrap)
        {
            errorMessage = "Bootstrap DNS 必须为纯 IP 地址"
            return
        }
        let trimmedTestURL = urlTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTestURL.isEmpty {
            guard let parsed = URL(string: trimmedTestURL),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  parsed.host != nil
            else {
                errorMessage = "测速地址必须为有效的 http/https 链接"
                return
            }
        }

        let parsedProtocolDefaults: TsubasaProtocolOptions?
        do {
            parsedProtocolDefaults = try protocolDraft.buildOptions()
        } catch {
            errorMessage = error.localizedDescription
            return
        }

        appState.config.settings.dns.remoteServer = trimmedRemote
        appState.config.settings.dns.directServer = trimmedDirect
        appState.config.settings.dns.bootstrapServer = trimmedBootstrap
        appState.config.settings.urlTestURL = trimmedTestURL.isEmpty ? TsubasaXConstants.defaultURLTest : trimmedTestURL
        appState.config.settings.protocolDefaults = parsedProtocolDefaults
        appState.saveConfig(requiresReconnect: true)
        dismiss()
    }

    private func isValidHostOrIP(_ value: String) -> Bool {
        if IPv4CIDR.isIPv4Literal(value) || IPv4CIDR.isIPv6Literal(value) {
            return true
        }
        guard !value.isEmpty, value.count <= 253 else { return false }
        let forbidden = CharacterSet.whitespacesAndNewlines
            .union(.controlCharacters)
            .union(CharacterSet(charactersIn: ":/?#[]@!$&'()*+,;="))
        guard value.rangeOfCharacter(from: forbidden) == nil else { return false }
        let labels = value.split(separator: ".", omittingEmptySubsequences: false)
        guard !labels.isEmpty else { return false }
        return labels.allSatisfy(isValidDNSLabel)
    }

    private func isValidDNSLabel(_ label: Substring) -> Bool {
        !label.isEmpty
            && label.count <= 63
            && !label.hasPrefix("-")
            && !label.hasSuffix("-")
            && label.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }
    }
}

extension NetworkAndDNSSettingsView {
    private var fakeIPBinding: Binding<Bool> {
        Binding(
            get: { !appState.config.settings.dns.disableFakeIP },
            set: { enabled in
                appState.config.settings.dns.disableFakeIP = !enabled
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var ipv6Binding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.dns.enableIPv6 },
            set: { val in
                appState.config.settings.dns.enableIPv6 = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var remoteProtocolBinding: Binding<RemoteDNSProtocol> {
        Binding(
            get: { appState.config.settings.dns.remoteProtocol },
            set: { newProto in
                appState.config.settings.dns.remoteProtocol = newProto
                let cur = remoteServer.trimmingCharacters(in: .whitespacesAndNewlines)
                if newProto == .doq, cur.isEmpty || cur == "1.1.1.1" {
                    remoteServer = "dns.adguard-dns.com"
                    appState.config.settings.dns.remoteServer = "dns.adguard-dns.com"
                } else if newProto != .doq, cur == "dns.adguard-dns.com" {
                    remoteServer = "1.1.1.1"
                    appState.config.settings.dns.remoteServer = "1.1.1.1"
                }
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var directProtocolBinding: Binding<DirectDNSProtocol> {
        Binding(
            get: { appState.config.settings.dns.directProtocol },
            set: { val in
                appState.config.settings.dns.directProtocol = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var tunStackBinding: Binding<IOSTUNStack> {
        Binding(
            get: { appState.config.settings.mobileNetwork.tunStack },
            set: { val in
                appState.config.settings.mobileNetwork.tunStack = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var conservativeMTUBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.conservativeMTU },
            set: { val in
                appState.config.settings.mobileNetwork.conservativeMTU = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var includeAllNetworksBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.includeAllNetworks },
            set: { val in
                appState.config.settings.mobileNetwork.includeAllNetworks = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var excludeLocalNetworksBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.excludeLocalNetworks },
            set: { val in
                appState.config.settings.mobileNetwork.excludeLocalNetworks = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var excludeAPNsBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.excludeAPNs },
            set: { val in
                appState.config.settings.mobileNetwork.excludeAPNs = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var logLevelBinding: Binding<String> {
        Binding(
            get: { appState.config.settings.logLevel },
            set: { val in
                appState.config.settings.logLevel = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }
}
