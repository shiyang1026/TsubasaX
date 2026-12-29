import SwiftUI
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXShared
import UIKit

struct IOSMeshCreateSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let onCreated: (MeshCreateResponse) -> Void

    @State private var deviceName = IOSMeshNameDefaults.defaultDeviceName()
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
        let fallback = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        NavigationStack {
            Form {
                Section("本机信息") {
                    IOSMeshNodeNameInputGroup(
                        label: "设备名称",
                        name: $deviceName,
                        allowEmpty: false,
                        fallback: fallback,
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
                    .disabled(isSubmitting || !isNameValid)
                }
            }
        }
    }

    private func submit() async {
        guard isNameValid else { return }
        isSubmitting = true
        errorMessage = nil
        serverSuggestion = nil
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

struct IOSMeshOwnerKeySheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    let created: MeshCreateResponse
    let onAddOtherDevice: () -> Void

    @State private var copyFeedbackTick = 0

    var body: some View {
        let lang = appState.config.settings.language
        NavigationStack {
            List {
                Section("一次性所有者密钥") {
                    TsubasaXInlineNoticeRow(
                        style: .warning,
                        message: "该所有者密钥仅展示一次且不会保存至本机磁盘，请立即离线妥善保管。"
                    )
                    Text(created.ownerKey)
                        .font(.footnote.monospaced())
                        .textSelection(.enabled)
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(
                            TsubasaXPalette.tileSurface(for: colorScheme),
                            in: RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
                        )
                }

                Section {
                    Button {
                        UIPasteboard.general.string = created.ownerKey
                        copyFeedbackTick += 1
                        appState.showToast("已复制所有者密钥", style: .success)
                    } label: {
                        Label("复制所有者密钥", systemImage: "doc.on.doc")
                            .frame(maxWidth: .infinity, alignment: .leading)
                    }

                    Button {
                        dismiss()
                        onAddOtherDevice()
                    } label: {
                        Text(AppStrings.text(.meshSaveAndAddDevice, language: lang))
                            .fontWeight(.semibold)
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)
                    .listRowInsets(EdgeInsets(top: 8, leading: 16, bottom: 8, trailing: 16))
                }
            }
            .listStyle(.insetGrouped)
            .sensoryFeedback(.success, trigger: copyFeedbackTick)
            .navigationTitle("请备份密钥")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}

struct IOSMeshJoinSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var line = ""
    @State private var deviceName = IOSMeshNameDefaults.defaultDeviceName()
    @State private var showScanner = false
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
        let fallback = UIDevice.current.userInterfaceIdiom == .pad ? "ipad" : "iphone"
        NavigationStack {
            Form {
                Section("邀请码或临时分享码") {
                    TextEditor(text: $line)
                        .font(.footnote.monospaced())
                        .frame(minHeight: 88)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                }

                Section("快捷填充") {
                    HStack(spacing: 12) {
                        PasteButton(payloadType: String.self) { items in
                            if let raw = items.first {
                                line = raw.trimmingCharacters(in: .whitespacesAndNewlines)
                            }
                        }
                        Spacer(minLength: 0)
                        Button {
                            showScanner = true
                        } label: {
                            Label("扫描二维码", systemImage: "qrcode.viewfinder")
                        }
                        .buttonStyle(.bordered)
                    }
                }

                Section("本机名称") {
                    IOSMeshNodeNameInputGroup(
                        label: "本机名称",
                        name: $deviceName,
                        allowEmpty: true,
                        fallback: fallback,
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
            .navigationTitle("加入网络")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(isSubmitting ? "加入中…" : "加入") {
                        Task { await submit() }
                    }
                    .disabled(
                        line.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                            || !isNameValidOrEmpty
                            || isSubmitting
                    )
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
        guard isNameValidOrEmpty else { return }
        isSubmitting = true
        errorMessage = nil
        serverSuggestion = nil
        defer { isSubmitting = false }
        let effectiveName = trimmedName.isEmpty ? IOSMeshNameDefaults.defaultDeviceName() : trimmedName
        do {
            _ = try await appState.joinMesh(line: line, deviceName: effectiveName)
            appState.showToast("已成功加入设备网络", style: .success)
            dismiss()
        } catch let meshErr as MeshControlClientError {
            serverSuggestion = meshErr.suggestedNodeName
            errorMessage = TsubasaXLogging.redactText(meshErr.localizedDescription)
        } catch {
            errorMessage = TsubasaXLogging.redactText(error.localizedDescription)
        }
    }
}

struct IOSMeshInviteSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let canManage: Bool
    @State private var isServerRole: Bool
    @State private var ownerKey = ""
    @State private var showAdvanced = false
    @State private var generatedLine: String?
    @State private var generatedForServer = false
    @State private var qrImage: UIImage?
    @State private var isSubmitting = false
    @State private var errorMessage: String?
    @State private var copyFeedbackTick = 0

    init(initialServerRole: Bool = false, canManage: Bool = true) {
        self.canManage = canManage
        _isServerRole = State(initialValue: initialServerRole)
    }

    var body: some View {
        let lang = appState.config.settings.language
        NavigationStack {
            Form {
                Section("24 小时一次性邀请") {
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
                    Button {
                        Task { await generate() }
                    } label: {
                        HStack {
                            Label(isSubmitting ? "生成中…" : "生成邀请二维码", systemImage: "qrcode")
                            Spacer()
                            if isSubmitting { ProgressView() }
                        }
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
                        copyFeedbackTick += 1
                        appState.showToast("已复制邀请码", style: .success)
                    }

                    if generatedForServer {
                        let guide = MeshServerGuideFormatter.setupGuide(inviteLine: generatedLine, language: lang)
                        Section(AppStrings.text(.meshServerGuideTitle, language: lang)) {
                            Text(AppStrings.text(.meshServerGuideHint, language: lang))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text(guide)
                                .font(.caption2.monospaced())
                                .textSelection(.enabled)
                            Button {
                                UIPasteboard.general.string = guide
                                copyFeedbackTick += 1
                                appState.showToast("已复制服务器接入指引", style: .success)
                            } label: {
                                Label(AppStrings.text(.meshServerGuideCopy, language: lang), systemImage: "doc.on.doc")
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .sensoryFeedback(.success, trigger: copyFeedbackTick)
            .navigationTitle(AppStrings.text(.meshAddDevice, language: lang))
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
        let selectedServer = isServerRole
        do {
            let line = try await appState.createMeshInvite(isServerRole: selectedServer, ownerKey: ownerKey)
            generatedLine = line
            generatedForServer = selectedServer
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
    @State private var copyFeedbackTick = 0

    var body: some View {
        NavigationStack {
            Form {
                Section("临时分享「\(node.name)」（24 小时）") {
                    TextField("端口号（如 8096）或 * 共享出口", text: $sharePort)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                    SecureField("所有者密钥（可选）", text: $ownerKey)
                    Button {
                        Task { await generate() }
                    } label: {
                        HStack {
                            Label(isSubmitting ? "生成中…" : "生成临时分享", systemImage: "qrcode")
                            Spacer()
                            if isSubmitting { ProgressView() }
                        }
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
                        copyFeedbackTick += 1
                        appState.showToast("已复制临时分享码", style: .success)
                    }
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .sensoryFeedback(.success, trigger: copyFeedbackTick)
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
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    let title: String
    let payload: String
    let qrImage: UIImage?
    let onCopy: () -> Void

    var body: some View {
        let borderOpacity: Double = contrast == .increased ? 0.36 : (colorScheme == .dark ? 0.22 : 0.12)
        let borderShape = RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
        Section(title) {
            if let qrImage {
                HStack {
                    Spacer()
                    Image(uiImage: qrImage)
                        .interpolation(.none)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 216, maxHeight: 216)
                        .padding(18)
                        .background(Color.white, in: borderShape)
                        .overlay(
                            borderShape.strokeBorder(
                                Color.primary.opacity(borderOpacity),
                                lineWidth: contrast == .increased ? 1.5 : 1
                            )
                        )
                        .shadow(color: .black.opacity(colorScheme == .dark ? 0.28 : 0.06), radius: 10, y: 4)
                    Spacer()
                }
                .padding(.vertical, 8)
            }
            Text(payload)
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(
                    TsubasaXPalette.tileSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
                )
            Button(action: onCopy) {
                Label("复制文本", systemImage: "doc.on.doc")
                    .frame(maxWidth: .infinity, alignment: .center)
            }
            .buttonStyle(.bordered)
        }
    }
}
