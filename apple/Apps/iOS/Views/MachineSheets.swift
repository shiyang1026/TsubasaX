import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared
import UIKit

struct IOSMeshCreateSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let onCreated: (MeshCreateResponse) -> Void

    @State private var deviceName = UIDevice.current.name
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("本机信息") {
                    TextField("设备名称", text: $deviceName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("创建网络")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSubmitting ? "创建中…" : "创建") {
                        Task { await submit() }
                    }
                    .disabled(isSubmitting)
                }
            }
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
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

struct IOSMeshOwnerKeySheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let created: MeshCreateResponse

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Text("该所有者密钥仅展示一次且不会保存至本机磁盘，请立即离线妥善保管。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    Text(created.ownerKey)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                } header: {
                    Text("一次性所有者密钥")
                }

                Section {
                    Button {
                        UIPasteboard.general.string = created.ownerKey
                        appState.showToast("已复制所有者密钥", style: .success)
                    } label: {
                        Label("复制所有者密钥", systemImage: "doc.on.doc")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("请备份密钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("我已保存") { dismiss() }
                }
            }
        }
    }
}

struct IOSMeshJoinSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var line = ""
    @State private var deviceName = ""
    @State private var showScanner = false
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("邀请码或临时分享码") {
                    TextEditor(text: $line)
                        .font(.footnote.monospaced())
                        .frame(minHeight: 88)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    TextField("本机名称（可选）", text: $deviceName)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }
                Section("快捷填充") {
                    PasteButton(payloadType: String.self) { items in
                        if let raw = items.first {
                            line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    }
                    Button {
                        showScanner = true
                    } label: {
                        Label("扫描二维码加入", systemImage: "qrcode.viewfinder")
                    }
                }
                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("加入或接收分享")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSubmitting ? "加入中…" : "加入") {
                        Task { await submit() }
                    }
                    .disabled(line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { payload in
                    line = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            _ = try await appState.joinMesh(line: line, deviceName: deviceName)
            appState.showToast("已成功加入设备网络", style: .success)
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

struct IOSMeshInviteSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var isServerRole = false
    @State private var ownerKey = ""
    @State private var generatedLine: String?
    @State private var qrImage: UIImage?
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("24 小时一次性邀请") {
                    Picker("设备角色", selection: $isServerRole) {
                        Text("个人设备").tag(false)
                        Text("服务器节点（可作出口与中转）").tag(true)
                    }
                    SecureField("所有者密钥（非管理员时填写）", text: $ownerKey)
                    Button(isSubmitting ? "生成中…" : "生成邀请二维码") {
                        Task { await generate() }
                    }
                    .disabled(isSubmitting)
                }

                if let generatedLine {
                    IOSMeshQRCodeResultSection(
                        title: "邀请二维码",
                        payload: generatedLine,
                        qrImage: qrImage
                    ) {
                        UIPasteboard.general.string = generatedLine
                        appState.showToast("已复制邀请码", style: .success)
                    }
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("邀请新设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func generate() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            let line = try await appState.createMeshInvite(isServerRole: isServerRole, ownerKey: ownerKey)
            generatedLine = line
            qrImage = QRCodeImageRenderer.renderImage(from: line)
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

struct IOSMeshShareSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let node: MeshNodeView

    @State private var sharePort = "*"
    @State private var ownerKey = ""
    @State private var generatedLine: String?
    @State private var qrImage: UIImage?
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("临时分享「\(node.name)」（24 小时）") {
                    TextField("端口号（如 8096）或 * 共享出口", text: $sharePort)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("所有者密钥（可选）", text: $ownerKey)
                    Button(isSubmitting ? "生成中…" : "生成临时分享") {
                        Task { await generate() }
                    }
                    .disabled(sharePort.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isSubmitting)
                }

                if let generatedLine {
                    IOSMeshQRCodeResultSection(
                        title: "分享二维码",
                        payload: generatedLine,
                        qrImage: qrImage
                    ) {
                        UIPasteboard.general.string = generatedLine
                        appState.showToast("已复制临时分享码", style: .success)
                    }
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("临时分享")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
        }
    }

    private func generate() async {
        let port = sharePort.trimmingCharacters(in: .whitespacesAndNewlines)
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            let line = try await appState.createMeshShare(targets: ["\(node.name):\(port)"], ownerKey: ownerKey)
            generatedLine = line
            qrImage = QRCodeImageRenderer.renderImage(from: line)
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

private struct IOSMeshQRCodeResultSection: View {
    let title: String
    let payload: String
    let qrImage: UIImage?
    let onCopy: () -> Void

    var body: some View {
        Section(title) {
            if let qrImage {
                HStack {
                    Spacer()
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 220, maxHeight: 220)
                        .padding(10)
                        .background(Color.white)
                    Spacer()
                }
            }
            Text(payload)
                .font(.caption.monospaced())
                .textSelection(.enabled)
            Button("复制文本", action: onCopy)
        }
    }
}

struct IOSMeshEditNodeSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let node: MeshNodeView

    @State private var name: String
    @State private var behindText: String
    @State private var allowExit: Bool
    @State private var allowRelay: Bool
    @State private var ownerKey = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    init(node: MeshNodeView) {
        self.node = node
        _name = State(initialValue: node.name)
        _behindText = State(initialValue: node.behind.joined(separator: ", "))
        _allowExit = State(initialValue: node.isExitCapable)
        _allowRelay = State(initialValue: node.isRelayCapable)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("设备名称与权限") {
                    TextField("设备名称", text: $name)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    Toggle("允许作为代理出口", isOn: $allowExit)
                    Toggle("允许作为中转节点", isOn: $allowRelay)
                    TextField("后方局域网网段（逗号分隔）", text: $behindText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("所有者密钥（高权限变更时填写）", text: $ownerKey)
                }
                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("编辑设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSubmitting ? "保存中…" : "保存") {
                        Task { await save() }
                    }
                    .disabled(isSubmitting)
                }
            }
        }
    }

    private func save() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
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
        do {
            try await appState.updateMeshNode(req)
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

struct IOSMeshRevokeSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let node: MeshNodeView

    @State private var ownerKey = ""
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("吊销「\(node.name)」") {
                    Text("吊销后将立即断开该设备与网络内所有节点的连接。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                    SecureField("所有者密钥（可选）", text: $ownerKey)
                }
                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("吊销设备")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSubmitting ? "吊销中…" : "确认吊销", role: .destructive) {
                        Task { await submit() }
                    }
                    .disabled(isSubmitting)
                }
            }
        }
    }

    private func submit() async {
        isSubmitting = true
        errorMessage = nil
        defer { isSubmitting = false }
        do {
            try await appState.revokeMeshMember(who: node.id, ownerKey: ownerKey)
            dismiss()
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}
