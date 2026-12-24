import OroDesignSystem
import OroShared
import SwiftUI

struct DiagnosticExportSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("将包含以下信息") {
                    checklistRow(
                        symbol: "checkmark.circle.fill",
                        tint: OroPalette.connected(for: colorScheme),
                        title: "脱敏后的配置摘要",
                        detail: "节点名称、服务器地址、网络与分流开关（订阅路径与凭据已自动隐藏）。"
                    )
                    checklistRow(
                        symbol: "checkmark.circle.fill",
                        tint: OroPalette.connected(for: colorScheme),
                        title: "近期运行与异常日志",
                        detail: "主应用与网络扩展的近期脱敏日志、崩溃记录与系统版本信息。"
                    )
                }

                Section("不会包含以下敏感数据") {
                    checklistRow(
                        symbol: "lock.shield.fill",
                        tint: OroPalette.brand(for: colorScheme),
                        title: "节点密码与密钥",
                        detail: "所有节点明文密码、派生密钥（PSK）、订阅令牌与系统钥匙串凭据均被严格剔除。"
                    )
                }

                Section {
                    if let url = appState.exportedDiagnosticURL {
                        ShareLink(item: url) {
                            Label("分享诊断包", systemImage: "square.and.arrow.up")
                                .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))

                        Button {
                            Task { await appState.exportDiagnosticBundleAsync() }
                        } label: {
                            HStack {
                                Label(
                                    appState.isExportingDiagnostic ? "正在重新生成…" : "重新生成最新诊断包",
                                    systemImage: "arrow.clockwise"
                                )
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
                            HStack(spacing: OroSpacing.sm) {
                                if appState.isExportingDiagnostic {
                                    ProgressView()
                                        .tint(.white)
                                }
                                Text(appState.isExportingDiagnostic ? "正在生成脱敏诊断包…" : "生成脱敏诊断包")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(appState.isExportingDiagnostic)
                        .listRowBackground(Color.clear)
                        .listRowInsets(EdgeInsets(top: 6, leading: 0, bottom: 6, trailing: 0))
                    }
                } footer: {
                    Text("诊断包单次体积上限为 20 MB，仅存储在本地缓存中，不会自动上传。")
                }
            }
            .listStyle(.insetGrouped)
            .navigationTitle("导出诊断包")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func checklistRow(
        symbol: String,
        tint: Color,
        title: String,
        detail: String
    ) -> some View {
        HStack(alignment: .top, spacing: OroSpacing.md) {
            Image(systemName: symbol)
                .foregroundStyle(tint)
                .font(.body.weight(.semibold))
                .padding(.top, 2)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 2)
    }
}
