import OroShared
import SwiftUI

struct AdvancedDNSSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var remoteServer = ""
    @State private var directServer = ""
    @State private var bootstrapServer = ""
    @State private var urlTestURL = ""
    @State private var logLevel = "info"
    @State private var didLoad = false
    @State private var errorMessage: String?

    private let logLevels = ["debug", "info", "warn", "error"]

    var body: some View {
        Form {
            Section {
                TextField("远程 DNS 主机（如 1.1.1.1 或 dns.adguard-dns.com）", text: $remoteServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("直连 DNS 主机（如 223.5.5.5）", text: $directServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                TextField("Bootstrap DNS IP（留空使用系统本地）", text: $bootstrapServer)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
            } header: {
                Text("DNS 服务器地址")
            } footer: {
                Text("当远程 DNS 协议为 DoQ 时，请填写支持 QUIC 的服务器（如 dns.adguard-dns.com）；Bootstrap DNS 若填写必须为纯 IPv4 或 IPv6 地址。")
            }

            Section("测速与日志") {
                TextField("测速目标 URL（HTTP/HTTPS）", text: $urlTestURL)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .keyboardType(.URL)
                Picker("核心日志级别", selection: $logLevel) {
                    ForEach(logLevels, id: \.self) { lvl in
                        Text(lvl.uppercased()).tag(lvl)
                    }
                }
            }

            if let errorMessage {
                Section {
                    Text(errorMessage)
                        .foregroundStyle(.red)
                        .font(.footnote)
                }
            }

            Section {
                Button("恢复默认 DNS 与测速参数") {
                    remoteServer = appState.config.settings.dns.remoteProtocol == .doq
                        ? "dns.adguard-dns.com"
                        : "1.1.1.1"
                    directServer = "223.5.5.5"
                    bootstrapServer = ""
                    urlTestURL = OroConstants.defaultURLTest
                    logLevel = "info"
                    errorMessage = nil
                }
            }
        }
        .navigationTitle("高级 DNS 与测速")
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
            errorMessage = "Bootstrap DNS 必须为有效的 IPv4 或 IPv6 地址"
            return
        }
        let trimmedTestURL = urlTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        if !trimmedTestURL.isEmpty {
            guard let parsed = URL(string: trimmedTestURL),
                  let scheme = parsed.scheme?.lowercased(),
                  scheme == "http" || scheme == "https",
                  parsed.host != nil
            else {
                errorMessage = "测速 URL 必须为有效的 http/https 地址"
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
        for label in labels {
            guard !label.isEmpty, label.count <= 63,
                  !label.hasPrefix("-"), !label.hasSuffix("-")
            else {
                return false
            }
            guard label.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-") }) else {
                return false
            }
        }
        return true
    }
}
