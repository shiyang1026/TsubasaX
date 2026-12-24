import OroDesignSystem
import OroShared
import SwiftUI

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @State private var showDiagnosticSheet = false
    @State private var showClearCacheConfirmation = false
    @State private var showClearAllConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                routingSection
                networkSection
                appearanceAndDiagnosticsSection
                aboutAndDataSection
            }
            .navigationTitle("设置")
            .sheet(isPresented: $showDiagnosticSheet) {
                DiagnosticExportSheet()
                    .environment(appState)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .confirmationDialog(
                "确认清理本地缓存与日志？",
                isPresented: $showClearCacheConfirmation,
                titleVisibility: .visible
            ) {
                Button("清理缓存与日志", role: .destructive) {
                    Task { await appState.clearCacheAndLogs() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将清除本地日志、历史诊断包与规则集回滚备份，保留全部节点、订阅、规则及系统 VPN 配置。")
            }
            .confirmationDialog(
                "确认清除 VPN 配置与全部本地数据？",
                isPresented: $showClearAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("彻底清除并重置", role: .destructive) {
                    Task { await appState.clearAllLocalDataAndVPN() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将移除系统“设置 -> 通用 -> VPN 与设备管理”中的 Oro Proxy 配置，并删除全部节点、订阅、规则缓存与系统钥匙串凭据。")
            }
        }
    }

    private var routingSection: some View {
        Section("分流与规则") {
            NavigationLink {
                UserRulesView()
            } label: {
                HStack {
                    Label("自定义规则", systemImage: "list.bullet.rectangle")
                    Spacer()
                    Text("\(appState.config.userRules.count) 条")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            NavigationLink {
                RulesetsSettingsView()
            } label: {
                HStack {
                    Label("内置规则集", systemImage: "square.stack.3d.down.right")
                    Spacer()
                    Text(ByteRateFormatter.formatDecimalBytes(appState.rulesetCachedBytes))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var networkSection: some View {
        Section {
            Toggle("按需自动连接", isOn: onDemandBinding)

            NavigationLink {
                NetworkAndDNSSettingsView()
            } label: {
                LabeledContent("DNS 与高级网络") {
                    Text(appState.config.settings.dns.remoteServer)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } header: {
            Text("网络与连接")
        } footer: {
            Text("开启“按需自动连接”后，系统在切换网络或唤醒时会自动恢复代理；连接酒店或校园认证 Wi-Fi 时建议先关闭。")
        }
    }

    private var appearanceAndDiagnosticsSection: some View {
        Section("外观与诊断") {
            Picker("外观主题", selection: themeBinding) {
                ForEach(ThemePreference.allCases) { item in
                    Text(item.displayTitle).tag(item)
                }
            }

            Button {
                showDiagnosticSheet = true
            } label: {
                Label("导出脱敏诊断包", systemImage: "doc.zipper")
            }
        }
    }

    private var aboutAndDataSection: some View {
        Section("数据与关于") {
            LabeledContent("应用版本") {
                Text(appVersionDisplay)
                    .monospacedDigit()
            }
            LabeledContent("核心引擎") {
                Text(appState.coreRuntime.version())
                    .font(.caption.monospaced())
                    .lineLimit(2)
            }

            Button {
                showClearCacheConfirmation = true
            } label: {
                Label("清理缓存与日志", systemImage: "eraser")
            }
            .disabled(appState.isBusy)

            Button(role: .destructive) {
                showClearAllConfirmation = true
            } label: {
                Label("清除 VPN 配置及全部数据", systemImage: "trash")
            }
            .disabled(appState.isBusy)
        }
    }

    private var onDemandBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.onDemandEnabled },
            set: { val in
                appState.config.settings.mobileNetwork.onDemandEnabled = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var themeBinding: Binding<ThemePreference> {
        Binding(
            get: { appState.config.settings.theme },
            set: { val in
                appState.config.settings.theme = val
                appState.saveConfig()
            }
        )
    }

    private var appVersionDisplay: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }
}
