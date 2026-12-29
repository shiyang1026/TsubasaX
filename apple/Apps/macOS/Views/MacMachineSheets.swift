import AppKit
import CoreGraphics
import SwiftUI
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacMeshCreateSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let onCreated: (MeshCreateResponse) -> Void

    @State private var deviceName = MeshNodeNameValidator.defaultMacOSHostName()
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var serverSuggestion: String?

    private var trimmedName: String {
        deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isNameValid: Bool {
        MeshNodeNameValidator.isValid(trimmedName)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("创建私有设备网络") {
                    MacMeshNodeNameInputGroup(
                        label: "本机名称",
                        prompt: "例如：macbook-pro",
                        name: $deviceName,
                        allowEmpty: false,
                        fallback: "mac",
                        language: appState.config.settings.language,
                        serverSuggestion: serverSuggestion
                    )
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
                    .disabled(isSubmitting || !isNameValid)
            }
            .padding(16)
        }
        .frame(width: 440, height: 280)
    }

    private func submit() {
        guard isNameValid else { return }
        isSubmitting = true
        errorMessage = nil
        serverSuggestion = nil
        Task {
            defer { isSubmitting = false }
            do {
                let created = try await appState.createMeshNetwork(deviceName: trimmedName)
                dismiss()
                onCreated(created)
            } catch let meshErr as MeshControlClientError {
                serverSuggestion = meshErr.suggestedNodeName
                errorMessage = TsubasaXLogging.redactText(meshErr.localizedDescription)
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}

struct MacMeshOwnerKeySheet: View {
    @Environment(\.dismiss) private var dismiss
    let created: MeshCreateResponse
    let language: AppLanguage
    let onCopy: (String, String) -> Void
    let onAddOtherDevice: () -> Void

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
                Button("完成") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(AppStrings.text(.meshSaveAndAddDevice, language: language)) {
                    dismiss()
                    onAddOtherDevice()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 500)
    }
}

struct MacMeshJoinSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState

    @State private var line = ""
    @State private var deviceName = MeshNodeNameValidator.defaultMacOSHostName()
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var serverSuggestion: String?

    private var trimmedName: String {
        deviceName.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isNameValidOrEmpty: Bool {
        trimmedName.isEmpty || MeshNodeNameValidator.isValid(trimmedName)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("加入已有网络或接收临时分享") {
                    TextField("邀请码或分享码", text: $line, prompt: Text("粘贴邀请或分享文本"))
                    MacMeshNodeNameInputGroup(
                        label: "本机名称",
                        prompt: "留空将自动使用本机名称",
                        name: $deviceName,
                        allowEmpty: true,
                        fallback: "mac",
                        language: appState.config.settings.language,
                        serverSuggestion: serverSuggestion
                    )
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
                    .disabled(
                        line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !isNameValidOrEmpty
                            || isSubmitting
                    )
            }
            .padding(16)
        }
        .frame(width: 480, height: 300)
    }

    private func submit() {
        guard isNameValidOrEmpty else { return }
        isSubmitting = true
        errorMessage = nil
        serverSuggestion = nil
        let effectiveName = trimmedName.isEmpty ? MeshNodeNameValidator.defaultMacOSHostName() : trimmedName
        Task {
            defer { isSubmitting = false }
            do {
                _ = try await appState.joinMesh(line: line, deviceName: effectiveName)
                dismiss()
                appState.showToast("已成功加入设备网络", style: .success)
            } catch let meshErr as MeshControlClientError {
                serverSuggestion = meshErr.suggestedNodeName
                errorMessage = TsubasaXLogging.redactText(meshErr.localizedDescription)
            } catch {
                errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
            }
        }
    }
}

struct MacMeshInviteSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let canManage: Bool

    @State private var isServerRole: Bool
    @State private var ownerKey = ""
    @State private var showAdvanced = false
    @State private var generatedLine: String?
    @State private var generatedForServer = false
    @State private var qrImage: CGImage?
    @State private var isSubmitting = false
    @State private var errorMessage: String?

    init(appState: MacAppState, initialServerRole: Bool = false, canManage: Bool = true) {
        self.appState = appState
        self.canManage = canManage
        _isServerRole = State(initialValue: initialServerRole)
    }

    var body: some View {
        let lang = appState.config.settings.language
        VStack(spacing: 0) {
            Form {
                Section("签发 24 小时一次性邀请码") {
                    Picker("设备角色", selection: $isServerRole) {
                        Text("个人设备").tag(false)
                        Text("服务器节点（VPS / 公网中转）").tag(true)
                    }
                    if canManage {
                        DisclosureGroup("高级选项", isExpanded: $showAdvanced) {
                            SecureField("所有者密钥（留空使用本机管理权限）", text: $ownerKey)
                        }
                    } else {
                        SecureField("所有者密钥（当前设备需填写）", text: $ownerKey)
                    }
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
                    if generatedForServer {
                        let guide = MeshServerGuideFormatter.setupGuide(inviteLine: generatedLine, language: lang)
                        Section(AppStrings.text(.meshServerGuideTitle, language: lang)) {
                            Text(AppStrings.text(.meshServerGuideHint, language: lang))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(guide)
                                .font(.system(size: 10.5, design: .monospaced))
                                .textSelection(.enabled)
                        }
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
                    if generatedForServer {
                        let guide = MeshServerGuideFormatter.setupGuide(inviteLine: generatedLine, language: lang)
                        Button(AppStrings.text(.meshServerGuideCopy, language: lang)) {
                            appState.copyText(guide, toastMessage: "已复制服务器接入指引")
                        }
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
        .frame(width: 480, height: sheetHeight)
    }

    private var sheetHeight: CGFloat {
        if generatedLine == nil {
            return showAdvanced ? 270 : 230
        }
        return generatedForServer ? 600 : 470
    }

    private func generate() {
        isSubmitting = true
        errorMessage = nil
        let selectedServer = isServerRole
        Task {
            defer { isSubmitting = false }
            do {
                let line = try await appState.createMeshInvite(isServerRole: selectedServer, ownerKey: ownerKey)
                generatedLine = line
                generatedForServer = selectedServer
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
