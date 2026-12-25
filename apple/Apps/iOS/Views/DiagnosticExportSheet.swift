import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct DiagnosticExportSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("诊断包范围") {
                    LabeledContent("包含", value: "脱敏配置 · 运行日志 · 版本")
                    LabeledContent("已剔除", value: "密码 · PSK · 令牌 · 钥匙串")
                }

                if let err = appState.diagnosticExportError, !err.isEmpty {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: err)
                    }
                }

                Section {
                    if let url = appState.exportedDiagnosticURL {
                        ShareLink(item: url) {
                            Label("分享诊断包", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))

                        Button {
                            Task { await appState.exportDiagnosticBundleAsync() }
                        } label: {
                            HStack {
                                Text(appState.isExportingDiagnostic ? "生成中…" : "重新生成")
                                Spacer()
                                if appState.isExportingDiagnostic {
                                    ProgressView()
                                }
                            }
                        }
                        .disabled(appState.isExportingDiagnostic)
                    } else {
                        Button {
                            Task { await appState.exportDiagnosticBundleAsync() }
                        } label: {
                            HStack(spacing: TsubasaXSpacing.sm) {
                                if appState.isExportingDiagnostic {
                                    ProgressView()
                                        .tint(.white)
                                }
                                Text(appState.isExportingDiagnostic ? "生成中…" : "生成诊断包")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
                        .disabled(appState.isExportingDiagnostic)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 0))
                    }
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("导出诊断包")
            .navigationBarTitleDisplayMode(.inline)
            .onDisappear {
                appState.diagnosticExportError = nil
            }
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }
}
