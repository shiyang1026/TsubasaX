import AppKit
import SwiftUI
import TsubasaXCoreBridge
import TsubasaXDesignSystem
import TsubasaXShared
import UniformTypeIdentifiers

struct ConfigExportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState

    @State private var exportMode: CoreSSOTBackupExportMode = .redacted
    @State private var confirmCredentialsRisk = false
    @State private var isExporting = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("导出模式") {
                    Picker("敏感信息处理", selection: $exportMode) {
                        Text("脱敏导出（推荐）").tag(CoreSSOTBackupExportMode.redacted)
                        Text("含明文凭据导出").tag(CoreSSOTBackupExportMode.withCredentials)
                    }
                    .pickerStyle(.radioGroup)

                    if exportMode == .redacted {
                        Text("自动清空节点密码与 PSK，并脱敏订阅 URL 中的敏感令牌参数，适合安全分享或归档。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        TsubasaXInlineNoticeRow(
                            style: .warning,
                            message: "导出文件将包含节点明文密码与完整订阅地址，请勿上传至公开位置。"
                        )
                        Toggle("我已了解明文凭据风险，并自行妥善保管导出文件", isOn: $confirmCredentialsRisk)
                    }
                }

                Section("包含内容") {
                    let manualCount = appState.config.nodes.count(where: { $0.subscriptionID == nil })
                    LabeledContent("手动节点", value: "\(manualCount) 个")
                    LabeledContent("订阅源", value: "\(appState.config.subscriptions.count) 个")
                    LabeledContent("自定义规则 / 策略组 / 规则集") {
                        Text(
                            "\(appState.config.userRules.count) / "
                                + "\(appState.config.customGroups.count) / "
                                + "\(appState.config.customRuleSets.count)"
                        )
                        .monospacedDigit()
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
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(isExporting ? "导出中…" : "导出 JSON…") {
                    performExport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isExporting || (exportMode == .withCredentials && !confirmCredentialsRisk))
            }
            .padding(16)
        }
        .frame(width: 470, height: 370)
    }

    private func performExport() {
        let panel = NSSavePanel()
        panel.title = "导出 TsubasaX 配置备份"
        panel.allowedContentTypes = [.json]
        let tag = exportMode == .redacted ? "redacted" : "credentials"
        panel.nameFieldStringValue = "tsubasax-backup-\(tag)-\(Int(Date().timeIntervalSince1970)).json"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }

        isExporting = true
        errorMessage = nil
        let selectedMode = exportMode
        Task {
            defer { isExporting = false }
            do {
                let json = try await appState.exportConfigBackupJSON(mode: selectedMode)
                try AtomicFileStore.writeAtomic(Data(json.utf8), to: destination)
                if selectedMode == .withCredentials {
                    try? FileManager.default.setAttributes(
                        [.posixPermissions: NSNumber(value: 0o600)],
                        ofItemAtPath: destination.path
                    )
                }
                appState.showToast("配置备份已导出", style: .success)
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

struct ConfigImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState

    @State private var selectedFileName = ""
    @State private var validationResult: CoreSSOTBackupValidationResult?
    @State private var applyMode: CoreSSOTBackupApplyMode = .merge
    @State private var isWorking = false
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("选择备份文件") {
                    HStack {
                        Text(selectedFileName.isEmpty ? "尚未选择 JSON 备份文件" : selectedFileName)
                            .foregroundStyle(selectedFileName.isEmpty ? .secondary : .primary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Spacer()
                        Button("选择文件…") { pickBackupFile() }
                            .disabled(isWorking)
                    }
                }

                if let result = validationResult {
                    previewSections(result)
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
                Button(isWorking ? "处理中…" : "确认导入") {
                    performImport()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(isWorking || validationResult == nil)
            }
            .padding(16)
        }
        .frame(width: 500, height: 460)
    }

    @ViewBuilder
    private func previewSections(_ result: CoreSSOTBackupValidationResult) -> some View {
        Section("校验预览") {
            let platform = result.backup.sourcePlatform.isEmpty ? "未知平台" : result.backup.sourcePlatform
            let schemaLabel = result.migrated
                ? "v\(result.schemaVersion)（已从 v\(result.originalSchemaVersion) 迁移）"
                : "v\(result.schemaVersion)"
            LabeledContent("来源 / 版本", value: "\(platform) · Schema \(schemaLabel)")
            LabeledContent("脱敏状态", value: result.redacted ? "已脱敏（不含凭据）" : "含凭据")
            LabeledContent("手动节点", value: "\(result.summary.manualNodeCount) 个")
            LabeledContent("订阅源", value: "\(result.summary.subscriptionCount) 个")
            LabeledContent("规则 / 策略组 / 规则集") {
                Text(
                    "\(result.summary.userRuleCount) / "
                        + "\(result.summary.customGroupCount) / "
                        + "\(result.summary.customRuleSetCount)"
                )
                .monospacedDigit()
            }
            if result.summary.nodesMissingCredentials > 0 {
                TsubasaXInlineNoticeRow(
                    style: .warning,
                    message: "\(result.summary.nodesMissingCredentials) 个节点缺少凭据，导入后将保持停用，补填密码后即可启用。"
                )
            }
            if result.summary.subscriptionsRedacted > 0 {
                TsubasaXInlineNoticeRow(
                    style: .warning,
                    message: "\(result.summary.subscriptionsRedacted) 个订阅地址已脱敏，刷新前需在订阅编辑中补全原始地址。"
                )
            }
            ForEach(result.warnings, id: \.self) { warning in
                TsubasaXInlineNoticeRow(style: .warning, message: warning)
            }
        }

        Section("导入方式") {
            Picker("应用策略", selection: $applyMode) {
                Text("合并到现有配置").tag(CoreSSOTBackupApplyMode.merge)
                Text("覆盖现有配置").tag(CoreSSOTBackupApplyMode.replace)
            }
            .pickerStyle(.radioGroup)
            if applyMode == .replace {
                Text("覆盖模式将清空当前全部节点、订阅、自定义规则与策略组，请确认后再导入。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func pickBackupFile() {
        let panel = NSOpenPanel()
        panel.title = "选择 TsubasaX 配置备份文件"
        panel.allowedContentTypes = [.json]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        guard panel.runModal() == .OK, let url = panel.url else { return }

        selectedFileName = url.lastPathComponent
        validationResult = nil
        errorMessage = nil
        isWorking = true
        Task {
            defer { isWorking = false }
            do {
                let data = try Data(contentsOf: url)
                guard let raw = String(data: data, encoding: .utf8) else {
                    errorMessage = "备份文件不是有效的 UTF-8 文本"
                    return
                }
                validationResult = try await appState.validateConfigBackupJSON(raw)
            } catch {
                errorMessage = "校验失败：\(error.localizedDescription)"
            }
        }
    }

    private func performImport() {
        guard let result = validationResult else { return }
        isWorking = true
        errorMessage = nil
        Task {
            defer { isWorking = false }
            do {
                try await appState.applyValidatedBackup(result, mode: applyMode)
                dismiss()
            } catch {
                errorMessage = "导入失败：\(error.localizedDescription)"
            }
        }
    }
}
