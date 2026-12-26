import SwiftUI
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXShared
import UniformTypeIdentifiers

struct ConfigBackupSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    @State private var exportMode: CoreSSOTBackupExportMode = .redacted
    @State private var exportedURL: URL?
    @State private var isExporting = false
    @State private var showCredentialExportConfirmation = false

    @State private var showFileImporter = false
    @State private var isValidating = false
    @State private var isApplying = false
    @State private var validatedBackup: CoreSSOTBackupValidationResult?
    @State private var applyMode: CoreSSOTBackupApplyMode = .merge
    @State private var showReplaceConfirmation = false

    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                exportSection
                importSection
                if let validation = validatedBackup {
                    previewSection(validation)
                }
                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle("配置导出与导入")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                        .disabled(isApplying)
                }
            }
            .onDisappear {
                appState.cleanupExportedBackupFile(at: exportedURL)
                exportedURL = nil
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.json]
            ) { result in
                handlePickedFile(result)
            }
            .confirmationDialog(
                "确认导出含明文凭据的备份？",
                isPresented: $showCredentialExportConfirmation,
                titleVisibility: .visible
            ) {
                Button("仍要导出含凭据备份", role: .destructive) {
                    Task { await runExport(mode: .withCredentials) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("含凭据备份会明文包含手动节点密码与完整订阅地址，请仅在个人受信任设备间安全传输。")
            }
            .confirmationDialog(
                "确认覆盖现有配置？",
                isPresented: $showReplaceConfirmation,
                titleVisibility: .visible
            ) {
                Button("覆盖并导入", role: .destructive) {
                    Task { await runApplyBackup(mode: .replace) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("覆盖模式会清除当前全部节点、订阅、规则与自定义策略组并替换为备份内容。")
            }
        }
    }

    private var exportSection: some View {
        Section {
            Picker("导出模式", selection: $exportMode) {
                Text("脱敏导出").tag(CoreSSOTBackupExportMode.redacted)
                Text("含凭据导出").tag(CoreSSOTBackupExportMode.withCredentials)
            }
            .pickerStyle(.segmented)
            .onChange(of: exportMode) { _, _ in
                appState.cleanupExportedBackupFile(at: exportedURL)
                exportedURL = nil
            }

            Text(
                exportMode == .redacted
                    ? "默认移除全部节点密码/PSK 并脱敏订阅令牌，适合安全分享或归档。"
                    : "保留手动节点明文凭据与完整订阅链接，适合个人换机无损迁移。"
            )
            .font(.caption)
            .foregroundStyle(.secondary)

            Button {
                if exportMode == .withCredentials {
                    showCredentialExportConfirmation = true
                } else {
                    Task { await runExport(mode: .redacted) }
                }
            } label: {
                HStack {
                    Label(isExporting ? "正在生成备份…" : "生成备份文件", systemImage: "square.and.arrow.up")
                    Spacer()
                    if isExporting {
                        ProgressView()
                    }
                }
            }
            .disabled(isExporting || isApplying)

            if let exportedURL {
                ShareLink(item: exportedURL) {
                    Label("保存或分享 JSON 备份", systemImage: "doc.badge.arrow.up")
                        .fontWeight(.semibold)
                }
            }
        } header: {
            Text("导出配置")
        }
    }

    private var importSection: some View {
        Section {
            Button {
                showFileImporter = true
            } label: {
                HStack {
                    Label(isValidating ? "正在校验备份…" : "从文件选择备份 (.json)", systemImage: "tray.and.arrow.down")
                    Spacer()
                    if isValidating {
                        ProgressView()
                    }
                }
            }
            .disabled(isValidating || isApplying)

            Text("导入后将在宿主应用内串行预派生 PSK 并安全写入系统钥匙串。")
                .font(.caption)
                .foregroundStyle(.secondary)
        } header: {
            Text("导入配置")
        }
    }

    private func previewSection(_ validation: CoreSSOTBackupValidationResult) -> some View {
        let summary = validation.summary
        return Section("导入预览与确认") {
            LabeledContent("备份版本") {
                Text("v\(validation.schemaVersion)\(validation.migrated ? "（已迁移）" : "")")
                    .monospacedDigit()
            }
            LabeledContent("凭据状态") {
                Text(validation.redacted ? "已脱敏" : "含凭据")
                    .foregroundStyle(validation.redacted ? TsubasaXPalette.warning(for: colorScheme) : .primary)
            }
            LabeledContent("手动节点") {
                Text(
                    summary.nodesMissingCredentials > 0
                        ? "\(summary.manualNodeCount)（缺凭据 \(summary.nodesMissingCredentials)）"
                        : "\(summary.manualNodeCount)"
                )
                .monospacedDigit()
            }
            LabeledContent("订阅源") {
                Text(
                    summary.subscriptionsRedacted > 0
                        ? "\(summary.subscriptionCount)（脱敏 \(summary.subscriptionsRedacted)）"
                        : "\(summary.subscriptionCount)"
                )
                .monospacedDigit()
            }
            LabeledContent("自定义规则 / 策略组 / 规则集") {
                Text("\(summary.userRuleCount) / \(summary.customGroupCount) / \(summary.customRuleSetCount)")
                    .monospacedDigit()
            }

            ForEach(validation.warnings, id: \.self) { warning in
                TsubasaXInlineNoticeRow(style: .warning, message: warning)
            }

            Picker("导入方式", selection: $applyMode) {
                Text("合并到现有配置").tag(CoreSSOTBackupApplyMode.merge)
                Text("覆盖现有配置").tag(CoreSSOTBackupApplyMode.replace)
            }

            Button {
                if applyMode == .replace {
                    showReplaceConfirmation = true
                } else {
                    Task { await runApplyBackup(mode: .merge) }
                }
            } label: {
                HStack {
                    Text(isApplying ? "正在导入并预派生密钥…" : "确认导入")
                        .fontWeight(.semibold)
                    Spacer()
                    if isApplying {
                        ProgressView()
                    }
                }
            }
            .disabled(isApplying)
        }
    }

    private func runExport(mode: CoreSSOTBackupExportMode) async {
        isExporting = true
        errorMessage = nil
        appState.cleanupExportedBackupFile(at: exportedURL)
        exportedURL = nil
        defer { isExporting = false }
        do {
            exportedURL = try await appState.exportConfigBackup(mode: mode)
        } catch {
            errorMessage = "导出失败：\(error.localizedDescription)"
        }
    }

    private func handlePickedFile(_ result: Result<URL, any Error>) {
        switch result {
        case let .success(url):
            Task {
                isValidating = true
                errorMessage = nil
                validatedBackup = nil
                defer { isValidating = false }
                do {
                    validatedBackup = try await appState.validateConfigBackupFile(at: url)
                } catch {
                    errorMessage = "备份校验失败：\(error.localizedDescription)"
                }
            }
        case let .failure(error):
            errorMessage = "读取文件失败：\(error.localizedDescription)"
        }
    }

    private func runApplyBackup(mode: CoreSSOTBackupApplyMode) async {
        guard let validation = validatedBackup else { return }
        isApplying = true
        errorMessage = nil
        defer { isApplying = false }
        do {
            let message = try await appState.applyValidatedConfigBackup(validation, mode: mode)
            appState.showToast(message, style: .success)
            dismiss()
        } catch {
            errorMessage = "应用配置失败：\(error.localizedDescription)"
        }
    }
}
