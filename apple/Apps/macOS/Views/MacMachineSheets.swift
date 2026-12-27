import AppKit
import CoreGraphics
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacMeshCreateSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let onCreated: (MeshCreateResponse) -> Void

    @State private var deviceName = Host.current().localizedName ?? "mac"
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("创建私有设备网络") {
                    TextField("本机名称", text: $deviceName, prompt: Text("例如：macbook"))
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
                Button(isSubmitting ? "创建中…" : "创建网络") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 400, height: 210)
    }

    private func submit() {
        isSubmitting = true
        errorMessage = nil
        Task {
            defer { isSubmitting = false }
            do {
                let created = try await appState.createMeshNetwork(deviceName: deviceName)
                dismiss()
                onCreated(created)
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}

struct MacMeshOwnerKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    let created: MeshCreateResponse
    let onCopy: (String, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("请立即备份所有者密钥")
                .font(.headline)
            Text("该密钥仅显示一次且不会保存在本机磁盘。后续邀请新管理员或吊销高权限设备时需要使用。")
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(created.ownerKey)
                .font(.system(size: 11.5, design: .monospaced))
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05))
            HStack {
                Button("复制密钥") {
                    onCopy(created.ownerKey, "已复制所有者密钥")
                }
                Spacer()
                Button("我已安全保存") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 460)
    }
}

struct MacMeshJoinSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState

    @State private var line = ""
    @State private var deviceName = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("加入网络或接收临时分享") {
                    TextField("邀请码或分享码", text: $line, prompt: Text("粘贴邀请或分享文本"))
                    TextField("本机名称（可选）", text: $deviceName, prompt: Text("留空自动命名"))
                }
                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .formStyle(.grouped)
            HStack {
                Button("从剪贴板粘贴") {
                    if let text = NSPasteboard.general.string(forType: .string) {
                        line = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isSubmitting ? "加入中…" : "确认加入") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 460, height: 240)
    }

    private func submit() {
        isSubmitting = true
        errorMessage = nil
        Task {
            defer { isSubmitting = false }
            do {
                _ = try await appState.joinMesh(line: line, deviceName: deviceName)
                dismiss()
                appState.showToast("已成功加入设备网络", style: .success)
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}

struct MacMeshInviteSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState

    @State private var isServerRole = false
    @State private var ownerKey = ""
    @State private var generatedLine: String?
    @State private var qrImage: CGImage?
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("签发 24 小时一次性邀请码") {
                    Picker("设备角色", selection: $isServerRole) {
                        Text("个人设备").tag(false)
                        Text("服务器节点（可作出口与中转）").tag(true)
                    }
                    SecureField("所有者密钥（本机非管理员时填写）", text: $ownerKey)
                }
                if let generatedLine {
                    Section("邀请码与二维码") {
                        if let qrImage {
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
                        Text(generatedLine)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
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
                if let generatedLine {
                    Button("复制邀请码") {
                        appState.copyText(generatedLine, toastMessage: "已复制邀请码")
                    }
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isSubmitting ? "生成中…" : "生成邀请码") { generate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 460, height: generatedLine == nil ? 250 : 470)
    }

    private func generate() {
        isSubmitting = true
        errorMessage = nil
        Task {
            defer { isSubmitting = false }
            do {
                let line = try await appState.createMeshInvite(isServerRole: isServerRole, ownerKey: ownerKey)
                generatedLine = line
                qrImage = try? QRCodeCodec.makeImage(payload: line, moduleScale: 8)
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}

struct MacMeshShareSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let node: MeshNodeView

    @State private var sharePort = "*"
    @State private var ownerKey = ""
    @State private var generatedLine: String?
    @State private var qrImage: CGImage?
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("临时分享「\(node.name)」给外部访客（24 小时）") {
                    TextField("端口或出口", text: $sharePort, prompt: Text("填端口号（如 8096）或 * 共享出口"))
                    SecureField("所有者密钥（可选）", text: $ownerKey)
                }
                if let generatedLine {
                    Section("分享二维码") {
                        if let qrImage {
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
                        Text(generatedLine)
                            .font(.system(size: 11, design: .monospaced))
                            .textSelection(.enabled)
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
                if let generatedLine {
                    Button("复制分享码") {
                        appState.copyText(generatedLine, toastMessage: "已复制临时分享码")
                    }
                }
                Spacer()
                Button("关闭") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isSubmitting ? "生成中…" : "生成临时分享") { generate() }
                    .buttonStyle(.borderedProminent)
                    .disabled(sharePort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 460, height: generatedLine == nil ? 250 : 470)
    }

    private func generate() {
        let port = sharePort.trimmingCharacters(in: .whitespacesAndNewlines)
        isSubmitting = true
        errorMessage = nil
        Task {
            defer { isSubmitting = false }
            do {
                let target = "\(node.name):\(port)"
                let line = try await appState.createMeshShare(targets: [target], ownerKey: ownerKey)
                generatedLine = line
                qrImage = try? QRCodeCodec.makeImage(payload: line, moduleScale: 8)
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}

struct MacMeshEditNodeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let node: MeshNodeView

    @State private var name: String
    @State private var behindText: String
    @State private var allowExit: Bool
    @State private var allowRelay: Bool
    @State private var ownerKey = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    init(appState: MacAppState, node: MeshNodeView) {
        self.appState = appState
        self.node = node
        _name = State(initialValue: node.name)
        _behindText = State(initialValue: node.behind.joined(separator: ", "))
        _allowExit = State(initialValue: node.isExitCapable)
        _allowRelay = State(initialValue: node.isRelayCapable)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("设备名称与权限") {
                    TextField("设备名称", text: $name)
                    Toggle("允许作为代理出口", isOn: $allowExit)
                    Toggle("允许作为中转节点", isOn: $allowRelay)
                    TextField("后方局域网网段", text: $behindText, prompt: Text("可选，逗号分隔，如 192.168.1.0/24"))
                    SecureField("所有者密钥（高权限变更时填写）", text: $ownerKey)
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
                Button(isSubmitting ? "保存中…" : "保存") { save() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 440, height: 300)
    }

    private func save() {
        isSubmitting = true
        errorMessage = nil
        var caps = node.canTokens
        if allowExit { caps.insert("exit") } else { caps.remove("exit") }
        if allowRelay { caps.insert("relay") } else { caps.remove("relay") }
        let behindList = behindText
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let cleanKey = ownerKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let req = MeshChangeRequest(
            who: node.id,
            name: name.trimmingCharacters(in: .whitespacesAndNewlines),
            can: caps.sorted().joined(separator: ","),
            behind: behindList,
            ownerKey: cleanKey.isEmpty ? nil : cleanKey
        )
        Task {
            defer { isSubmitting = false }
            do {
                try await appState.updateMeshNode(req)
                dismiss()
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}

struct MacMeshRevokeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let node: MeshNodeView

    @State private var ownerKey = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("吊销「\(node.name)」访问权限") {
                    Text("吊销后将立即断开该设备与网络内所有节点的连接。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    SecureField("所有者密钥（可选）", text: $ownerKey)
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
                Button(isSubmitting ? "吊销中…" : "确认吊销", role: .destructive) { submit() }
                    .buttonStyle(.borderedProminent)
                    .disabled(isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 420, height: 220)
    }

    private func submit() {
        isSubmitting = true
        errorMessage = nil
        Task {
            defer { isSubmitting = false }
            do {
                try await appState.revokeMeshMember(who: node.id, ownerKey: ownerKey)
                dismiss()
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}
