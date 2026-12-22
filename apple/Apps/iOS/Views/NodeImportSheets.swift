import OroShared
import SwiftUI
import UIKit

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
                    TextField("订阅地址（https://.../sub/...）", text: $url)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                    Picker("刷新周期", selection: $cadence) {
                        Text("手动").tag(SubscriptionCadence.manual)
                        Text("每 6 小时").tag(SubscriptionCadence.every6Hours)
                        Text("每天").tag(SubscriptionCadence.daily)
                        Text("每周").tag(SubscriptionCadence.weekly)
                    }
                    Button("从剪贴板粘贴") {
                        if let raw = UIPasteboard.general.string {
                            url = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    Button("扫描二维码填充") {
                        showScanner = true
                    }
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("添加远端订阅")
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
                    let trimmed = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let parsedURL = URL(string: trimmed),
                       let extracted = appState.extractOroProxySubscription(from: parsedURL)
                    {
                        url = extracted.url
                        if name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty, !extracted.name.isEmpty {
                            name = extracted.name
                        }
                    } else {
                        url = trimmed
                    }
                }
            }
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
            errorMessage = error.localizedDescription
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
                Section {
                    TextEditor(text: $uriText)
                        .font(.footnote.monospaced())
                        .frame(minHeight: 120)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Button("从剪贴板读取") {
                        if let raw = UIPasteboard.general.string {
                            uriText = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    Button("扫描二维码填充") {
                        showScanner = true
                    }
                } header: {
                    Text("tsubasa:// 链接或批量内容")
                } footer: {
                    Text("支持单条 tsubasa:// 链接、多行批量粘贴或 Base64 编码的订阅内容。")
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("导入节点链接")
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
            let count = try await appState.importURIsOrPayload(uriText)
            if count > 1 {
                appState.bannerMessage = "已批量导入 \(count) 个节点"
            }
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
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
    @State private var obfsPrefix = "tls"
    @State private var sni = ""
    @State private var pin = ""
    @State private var look = ""
    @State private var via = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    private let transports = ["udp", "auto", "tcp", "faketcp", "faketcp-auto"]

    var body: some View {
        NavigationStack {
            Form {
                Section("基础配置") {
                    TextField("节点名称（可选）", text: $name)
                    TextField("服务器地址（host:port）", text: $server)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("节点密码", text: $password)
                    Picker("传输方式", selection: $transport) {
                        ForEach(transports, id: \.self) { item in
                            Text(item.uppercased()).tag(item)
                        }
                    }
                }

                Section("高级传输与伪装（可选）") {
                    Toggle("启用混淆（obfs）", isOn: $obfs)
                    if obfs {
                        Picker("混淆前缀", selection: $obfsPrefix) {
                            Text("TLS 记录头").tag("tls")
                            Text("随机负载").tag("none")
                        }
                    }
                    TextField("SNI（用于 TCP/TLS 或 look）", text: $sni)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("TLS 证书 SHA-256 指纹", text: $pin)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Picker("外层伪装（look）", selection: $look) {
                        Text("关闭").tag("")
                        Text("QUIC").tag("quic")
                        Text("TLS").tag("tls")
                    }
                    SecureField("中继跳密码（via，可选）", text: $via)
                }

                if let errorMessage {
                    Section {
                        Text(errorMessage)
                            .foregroundStyle(.red)
                            .font(.footnote)
                    }
                }
            }
            .navigationTitle("手动添加节点")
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

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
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
                    via: via
                )
            )
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
