import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct SettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var showDiagnosticSheet = false
    @State private var showConfigBackupSheet = false
    @State private var showClearCacheConfirmation = false
    @State private var showClearAllConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                routingSection
                networkSection
                generalSection
                dataSection
                aboutSection
            }
            .contentMargins(.bottom, 28, for: .scrollContent)
            .navigationTitle(AppStrings.text(.navSettings, language: appState.config.settings.language))
            .sheet(isPresented: $showDiagnosticSheet) {
                DiagnosticExportSheet()
                    .environment(appState)
                    .presentationDetents([.medium, .large])
                    .presentationDragIndicator(.visible)
            }
            .sheet(isPresented: $showConfigBackupSheet) {
                ConfigBackupSheet()
                    .environment(appState)
            }
            .confirmationDialog(
                "清理缓存与日志？",
                isPresented: $showClearCacheConfirmation,
                titleVisibility: .visible
            ) {
                Button("清理", role: .destructive) {
                    Task { await appState.clearCacheAndLogs() }
                }
                Button("取消", role: .cancel) {}
            }
            .confirmationDialog(
                "重置所有数据与 VPN 配置？",
                isPresented: $showClearAllConfirmation,
                titleVisibility: .visible
            ) {
                Button("重置全部", role: .destructive) {
                    Task { await appState.clearAllLocalDataAndVPN() }
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    private var routingSection: some View {
        Section("分流") {
            NavigationLink {
                UserRulesView()
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("list.bullet.rectangle.fill", tint: TsubasaXPalette.badgeBlue(for: colorScheme))
                    Text("自定义规则")
                    Spacer()
                    Text("\(appState.config.userRules.count)")
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }

            NavigationLink {
                RulesetsSettingsView()
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("square.stack.3d.up.fill", tint: TsubasaXPalette.badgeGreen(for: colorScheme))
                    Text("规则集")
                    Spacer()
                    Text(ByteRateFormatter.formatDecimalBytes(appState.rulesetCachedBytes))
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                }
            }
        }
    }

    private var networkSection: some View {
        let lang = appState.config.settings.language
        return Section {
            Toggle(isOn: onDemandBinding) {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("bolt.fill", tint: TsubasaXPalette.badgeBlue(for: colorScheme))
                    Text(AppStrings.text(.settingsOnDemandTitle, language: lang))
                }
            }

            NavigationLink {
                NetworkAndDNSSettingsView()
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("globe", tint: TsubasaXPalette.badgeOrange(for: colorScheme))
                    Text("DNS 与高级网络")
                        .layoutPriority(1)
                    Spacer()
                    Text(appState.config.settings.dns.remoteServer)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        } header: {
            Text("网络")
        } footer: {
            Text(AppStrings.text(.settingsOnDemandFooter, language: lang))
        }
    }

    private var generalSection: some View {
        Section("通用") {
            Picker(selection: themeBinding) {
                ForEach(ThemePreference.allCases) { item in
                    Text(item.displayTitle).tag(item)
                }
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("circle.lefthalf.filled", tint: .indigo)
                    Text("外观")
                }
            }

            Picker(selection: languageBinding) {
                ForEach(AppLanguage.allCases) { item in
                    Text(item.displayTitle).tag(item)
                }
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("character.book.closed.fill", tint: .blue)
                    Text(AppStrings.text(.settingsLanguage, language: appState.config.settings.language))
                }
            }

            Button {
                showDiagnosticSheet = true
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("doc.zipper", tint: .teal)
                    Text("导出诊断包")
                        .foregroundStyle(.primary)
                }
            }
        }
    }

    private var dataSection: some View {
        Section("数据") {
            Button {
                showConfigBackupSheet = true
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge(
                        "arrow.up.arrow.down.circle.fill",
                        tint: TsubasaXPalette.badgeBlue(for: colorScheme)
                    )
                    Text("配置导出与导入")
                        .foregroundStyle(.primary)
                }
            }
            .disabled(appState.isBusy)

            Button {
                showClearCacheConfirmation = true
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("eraser.fill", tint: .gray)
                    Text("清理缓存与日志")
                        .foregroundStyle(.primary)
                }
            }
            .disabled(appState.isBusy)

            Button(role: .destructive) {
                showClearAllConfirmation = true
            } label: {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("trash.fill", tint: TsubasaXPalette.badgeRed(for: colorScheme))
                    Text("重置全部数据")
                }
            }
            .disabled(appState.isBusy)
        }
    }

    private var aboutSection: some View {
        Section("关于") {
            HStack(spacing: 12) {
                TsubasaXIconBadge("info.circle.fill", tint: TsubasaXPalette.badgeBlue(for: colorScheme))
                Text("版本")
                Spacer()
                Text(appVersionDisplay)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }

            HStack(spacing: 12) {
                TsubasaXIconBadge("cpu.fill", tint: .indigo)
                Text("核心")
                Spacer()
                Text(appState.coreRuntime.version())
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
        }
    }

    private var onDemandBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.onDemandEnabled },
            set: { val in
                Task { await appState.setOnDemandEnabled(val) }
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

    private var languageBinding: Binding<AppLanguage> {
        Binding(
            get: { appState.config.settings.language },
            set: { val in
                appState.setAppLanguage(val)
            }
        )
    }

    private var appVersionDisplay: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }
}
