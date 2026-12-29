import CoreGraphics
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacLANDeviceKeysSection: View {
    @Bindable var appState: MacAppState
    @State private var showAddSheet = false
    @State private var qrDevice: LANDeviceKey?
    @State private var lanHost = "127.0.0.1"

    private var devices: [LANDeviceKey] {
        appState.config.settings.desktopNetwork.lanDevices
    }

    private var mixedPort: UInt16 {
        let port = appState.config.settings.desktopNetwork.mixedPort
        return port > 0 ? port : 7890
    }

    var body: some View {
        Section {
            let lang = appState.config.settings.language
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(AppStrings.text(.lanKeysTitle, language: lang))
                    Text("按设备颁发独立 256-bit 鉴权密钥，配合私网源地址保护避免开放代理风险")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button(AppStrings.text(.lanKeysAdd, language: lang)) {
                    showAddSheet = true
                }
            }

            if devices.isEmpty {
                Text("尚未添加设备密钥；添加后局域网设备需携带对应账号与密钥接入代理端口。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(devices) { device in
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(device.name)
                                .font(.system(size: 12.5, weight: .medium))
                            Text("\(LANDeviceKeyGenerator.keyPrefix)•••••••• · \(lanHost):\(String(mixedPort))")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button("二维码") {
                            qrDevice = device
                        }
                        Button("复制") {
                            let uri = LANDeviceKeyGenerator.proxyURI(
                                scheme: "socks5",
                                host: lanHost,
                                port: mixedPort,
                                device: device
                            )
                            appState.copyText(uri, toastMessage: "已复制「\(device.name)」SOCKS5 代理地址")
                        }
                        Button("吊销", role: .destructive) {
                            Task { await appState.revokeLANDeviceKey(id: device.id) }
                        }
                    }
                }
            }
        } header: {
            Text("局域网设备密钥（\(devices.count)）")
        }
        .onAppear {
            lanHost = LANDeviceKeyGenerator.localLANIPv4Address() ?? "127.0.0.1"
        }
        .sheet(isPresented: $showAddSheet) {
            MacAddLANDeviceKeySheet(appState: appState) { created in
                qrDevice = created
            }
        }
        .sheet(item: $qrDevice) { device in
            MacLANDeviceKeyQRSheet(
                appState: appState,
                device: device,
                host: lanHost,
                port: mixedPort
            )
        }
    }
}

private struct MacAddLANDeviceKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let onCreated: (LANDeviceKey) -> Void

    @State private var deviceName = ""
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("颁发局域网设备密钥") {
                    TextField("设备名称", text: $deviceName, prompt: Text("例如：living-room-tv"))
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
                Button(isSubmitting ? "生成中…" : "生成密钥") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 400, height: 200)
    }

    private func submit() {
        isSubmitting = true
        errorMessage = nil
        Task {
            defer { isSubmitting = false }
            do {
                let created = try await appState.addLANDeviceKey(name: deviceName)
                dismiss()
                onCreated(created)
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}

private struct MacLANDeviceKeyQRSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let device: LANDeviceKey
    let host: String
    let port: UInt16

    @State private var selectedScheme = "socks5"

    private var proxyURI: String {
        LANDeviceKeyGenerator.proxyURI(scheme: selectedScheme, host: host, port: port, device: device)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("局域网代理配置 · \(device.name)")
                .font(.headline)

            Picker("协议格式", selection: $selectedScheme) {
                Text("SOCKS5").tag("socks5")
                Text("HTTP").tag("http")
            }
            .pickerStyle(.segmented)

            if let qrImage = try? QRCodeCodec.makeImage(payload: proxyURI, moduleScale: 8) {
                HStack {
                    Spacer()
                    Image(decorative: qrImage, scale: 1)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(width: 170, height: 170)
                        .padding(10)
                        .background(Color.white)
                    Spacer()
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text("代理地址（含独立设备密钥，请勿外泄）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Text(proxyURI)
                    .font(.system(size: 11, design: .monospaced))
                    .textSelection(.enabled)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.primary.opacity(0.05))
            }

            HStack {
                Button("复制 \(selectedScheme.uppercased()) 地址") {
                    appState.copyText(proxyURI, toastMessage: "已复制「\(device.name)」\(selectedScheme.uppercased()) 代理地址")
                }
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 440)
    }
}
