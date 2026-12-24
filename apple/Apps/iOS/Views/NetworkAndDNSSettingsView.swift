import OroDesignSystem
import OroShared
import SwiftUI

struct NetworkAndDNSSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var remoteServer = ""
    @State private var directServer = ""
    @State private var bootstrapServer = ""
    @State private var urlTestURL = ""
    @State private var logLevel = AppSettings.defaultLogLevel
    @State private var didLoad = false
    @State private var errorMessage: String?

    private let logLevels = ["debug", "info", "warn", "error"]

    var body: some View {
        Form {
            dnsProtocolSection
            dnsAddressSection
            compatibilitySection
            diagnosticsSection

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(OroPalette.danger(for: colorScheme))
                        .font(.footnote)
                }
            }

            Section {
                Button("恢复默认 DNS 与测速参数") {
                    let defaultRemote = appState.config.settings.dns.remoteProtocol == .doq
                        ? "dns.adguard-dns.com"
                        : "1.1.1.1"
                    remoteServer = defaultRemote
                    directServer = "223.5.5.5"
                    bootstrapServer = ""
                    urlTestURL = OroConstants.defaultURLTest
                    logLevel = AppSettings.defaultLogLevel
                    errorMessage = nil
                    appState.config.settings.dns.remoteServer = defaultRemote
                    appState.config.settings.dns.directServer = "223.5.5.5"
                    appState.config.settings.dns.bootstrapServer = ""
                    appState.config.settings.urlTestURL = OroConstants.defaultURLTest
                    appState.config.settings.logLevel = AppSettings.defaultLogLevel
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
            logLevel = appState.config.settings.logLevel
        }
        .toolbar {
            ToolbarItem(placement: .confirmationAction) {
                Button("保存") { save() }
            }
        }
    }

    private var dnsProtocolSection: some View {
        Section {
            Toggle("虚拟 IP 加速（FakeIP）", isOn: fakeIPBinding)
            Toggle("启用 IPv6 代理", isOn: ipv6Binding)

            Picker("远程 DNS 协议", selection: remoteProtocolBinding) {
                Text("DoH").tag(RemoteDNSProtocol.doh)
                Text("DoT").tag(RemoteDNSProtocol.dot)
                Text("DoQ").tag(RemoteDNSProtocol.doq)
            }

            Picker("直连 DNS 协议", selection: directProtocolBinding) {
                Text("DoH").tag(DirectDNSProtocol.doh)
                Text("DoT").tag(DirectDNSProtocol.dot)
                Text("UDP").tag(DirectDNSProtocol.udp)
                Text("系统本地").tag(DirectDNSProtocol.local)
            }
        } header: {
            Text("DNS 与 IPv6")
        } footer: {
            Text("关闭 IPv6 代理时，系统仍会接管默认 IPv6 路由并即时拦截，避免经物理网卡泄漏。")
        }
    }

    private var dnsAddressSection: some View {
        Section {
            TextField("远程 DNS 主机（如 1.1.1.1）", text: $remoteServer)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("直连 DNS 主机（如 223.5.5.5）", text: $directServer)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
            TextField("引导 DNS IP（留空使用系统本地）", text: $bootstrapServer)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
        } header: {
            Text("DNS 服务器地址")
        } footer: {
            Text("仅填写主机名或 IP，无需协议前缀；使用 DoQ 时请填写支持 QUIC 的主机，引导 DNS 必须为纯 IP 地址。")
        }
    }

    private var compatibilitySection: some View {
        Section {
            Picker("虚拟网卡协议栈", selection: tunStackBinding) {
                Text("系统原生（推荐）").tag(IOSTUNStack.system)
                Text("用户态兼容（gVisor）").tag(IOSTUNStack.gvisor)
            }

            Toggle("弱网保守 MTU（1280）", isOn: conservativeMTUBinding)
            Toggle("接管全部系统流量", isOn: includeAllNetworksBinding)

            if appState.config.settings.mobileNetwork.includeAllNetworks {
                Toggle("放行局域网（隔空投送 / 投屏）", isOn: excludeLocalNetworksBinding)
                Toggle("放行系统推送（APNs）", isOn: excludeAPNsBinding)
            }
        } header: {
            Text("系统网络兼容")
        } footer: {
            Text(
                "修改以上参数后需重新连接生效；开启“接管全部系统流量”时协议栈会自动切换为兼容模式。"
                    + "如 Safari 出现分流冲突，请在系统网络设置中关闭“限制 IP 地址跟踪”或 iCloud 专用代理。"
            )
        }
    }

    private var diagnosticsSection: some View {
        Section("测速与日志级别") {
            TextField("测速地址（HTTP/HTTPS）", text: $urlTestURL)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .keyboardType(.URL)

            Picker("核心日志级别", selection: $logLevel) {
                ForEach(logLevels, id: \.self) { lvl in
                    Text(lvl.uppercased()).tag(lvl)
                }
            }
        }
    }

    private func save() {
        let trimmedRemote = remoteServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedRemote.isEmpty, !isValidHostOrIP(trimmedRemote) {
            errorMessage = "远程 DNS 仅填写主机名或 IP，无需协议前缀或路径"
            return
        }
        let trimmedDirect = directServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedDirect.isEmpty, !isValidHostOrIP(trimmedDirect) {
            errorMessage = "直连 DNS 仅填写主机名或 IP，无需协议前缀或路径"
            return
        }
        let trimmedBootstrap = bootstrapServer.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedBootstrap.isEmpty,
           !IPv4CIDR.isIPv4Literal(trimmedBootstrap),
           !IPv4CIDR.isIPv6Literal(trimmedBootstrap)
        {
            errorMessage = "引导 DNS 必须为有效的 IPv4 或 IPv6 地址"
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

        appState.config.settings.dns.remoteServer = trimmedRemote
        appState.config.settings.dns.directServer = trimmedDirect
        appState.config.settings.dns.bootstrapServer = trimmedBootstrap
        appState.config.settings.urlTestURL = trimmedTestURL.isEmpty ? OroConstants.defaultURLTest : trimmedTestURL
        appState.config.settings.logLevel = logLevel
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
}
