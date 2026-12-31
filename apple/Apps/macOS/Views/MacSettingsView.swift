import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacSettingsView: View {
    @Bindable var appState: MacAppState

    var body: some View {
        TabView {
            GeneralSettingsTab(appState: appState)
                .tabItem { Label("通用", systemImage: "gearshape") }

            NetworkSettingsTab(appState: appState)
                .tabItem { Label("网络", systemImage: "network") }

            DNSAndCoreSettingsTab(appState: appState)
                .tabItem { Label("DNS 与核心", systemImage: "globe") }

            UpdateSettingsTab(appState: appState)
                .tabItem { Label("更新", systemImage: "arrow.down.circle") }
        }
        .frame(width: 480)
    }
}

struct GeneralSettingsTab: View {
    @Bindable var appState: MacAppState
    @State private var showExportSheet = false
    @State private var showImportSheet = false

    var body: some View {
        Form {
            Section {
                Picker("外观", selection: $appState.config.settings.theme) {
                    ForEach(ThemePreference.allCases) { item in
                        Text(item.displayTitle).tag(item)
                    }
                }
                .onChange(of: appState.config.settings.theme) { appState.persistConfig() }

                Picker(
                    AppStrings.text(.settingsLanguage, language: appState.config.settings.language),
                    selection: Binding(
                        get: { appState.config.settings.language },
                        set: { appState.setAppLanguage($0) }
                    )
                ) {
                    ForEach(AppLanguage.allCases) { item in
                        Text(item.displayTitle).tag(item)
                    }
                }

                Toggle(
                    "登录时自动启动",
                    isOn: Binding(
                        get: { appState.config.settings.desktopPreferences.launchAtLogin },
                        set: { appState.setLaunchAtLogin($0) }
                    )
                )

                Toggle(
                    "关闭主窗口后隐藏程序坞图标",
                    isOn: $appState.config.settings.desktopPreferences.hideDockOnWindowClose
                )
                .onChange(of: appState.config.settings.desktopPreferences.hideDockOnWindowClose) {
                    appState.persistConfig()
                }
            }

            Section {
                Toggle(
                    "在菜单栏显示实时速率",
                    isOn: $appState.config.settings.desktopPreferences.showMenuBarSpeed
                )
                .onChange(of: appState.config.settings.desktopPreferences.showMenuBarSpeed) {
                    appState.persistConfig()
                    appState.reconcileLiveSubscriptions()
                }

                Toggle(
                    "代理运行时退出前确认",
                    isOn: $appState.config.settings.desktopPreferences.confirmQuitWhenActive
                )
                .onChange(of: appState.config.settings.desktopPreferences.confirmQuitWhenActive) {
                    appState.persistConfig()
                }

                Picker("终端代理命令格式", selection: $appState.config.settings.desktopPreferences.shellExportFormat) {
                    Text("zsh / bash").tag(ShellExportFormat.zshBash)
                    Text("fish").tag(ShellExportFormat.fish)
                }
                .onChange(of: appState.config.settings.desktopPreferences.shellExportFormat) {
                    appState.persistConfig()
                }
            }

            Section("配置备份与迁移") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("跨端配置备份")
                        Text("导出或导入手动节点、订阅源、规则、策略组与核心设置")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("导出配置…") { showExportSheet = true }
                    Button("导入配置…") { showImportSheet = true }
                }
            }
        }
        .macSettingsForm()
        .sheet(isPresented: $showExportSheet) {
            ConfigExportSheet(appState: appState)
        }
        .sheet(isPresented: $showImportSheet) {
            ConfigImportSheet(appState: appState)
        }
    }
}

struct NetworkSettingsTab: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var appState: MacAppState
    @State private var portText = ""
    @FocusState private var isPortFocused: Bool
    @State private var showBypassEditor = false
    @State private var showRemoveServiceConfirm = false

    var body: some View {
        Form {
            Section("代理") {
                LabeledContent("本地混合端口") {
                    TextField("", text: $portText)
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 72)
                        .focused($isPortFocused)
                        .onSubmit { applyPortChange() }
                        .onChange(of: isPortFocused) { _, focused in
                            if !focused { applyPortChange() }
                        }
                }

                Toggle("允许局域网设备接入", isOn: $appState.config.settings.desktopNetwork.allowLAN)
                    .onChange(of: appState.config.settings.desktopNetwork.allowLAN) {
                        appState.persistConfig()
                        Task { await appState.reloadRunningCoreIfNeeded() }
                    }

                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("代理绕过列表")
                        Text("已配置 \(appState.config.settings.desktopNetwork.systemProxyBypassDomains.count) 条本机与内网规则")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Button("编辑…") {
                        showBypassEditor = true
                    }
                }
            }

            if appState.config.settings.desktopNetwork.allowLAN {
                MacLANDeviceKeysSection(appState: appState)
            }

            Section("TUN 增强模式") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("系统特权服务")
                        HStack(spacing: 5) {
                            Circle()
                                .fill(daemonStatusDotColor)
                                .frame(width: 6, height: 6)
                            Text(daemonSubtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    Spacer()
                    let lang = appState.config.settings.language
                    switch appState.daemonState {
                    case .notInstalled:
                        Button(AppStrings.text(.macDaemonActionInstall, language: lang)) {
                            Task { await appState.enablePrivilegedServiceAndRetry() }
                        }
                        .disabled(appState.isTransitioning)
                    case .installed:
                        Button(AppStrings.text(.macDaemonActionRemove, language: lang), role: .destructive) {
                            showRemoveServiceConfirm = true
                        }
                        .disabled(appState.isTransitioning)
                    case .needsUpdate:
                        HStack(spacing: 6) {
                            Button(AppStrings.text(.macDaemonActionUpdate, language: lang)) {
                                Task { await appState.updatePrivilegedDaemonVersion() }
                            }
                            .disabled(appState.isTransitioning)
                            Button(AppStrings.text(.macDaemonActionRemove, language: lang), role: .destructive) {
                                showRemoveServiceConfirm = true
                            }
                            .disabled(appState.isTransitioning)
                        }
                    case .unavailable:
                        Text(AppStrings.text(.macDaemonStatusUnavailable, language: lang))
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }

                Toggle(isOn: $appState.config.settings.desktopNetwork.excludeLocalAndContinuityInTUN) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("局域网与接力直连")
                        Text("自动绕过内网、AirDrop、iPhone 镜像与 Tailscale")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .onChange(of: appState.config.settings.desktopNetwork.excludeLocalAndContinuityInTUN) {
                    appState.persistConfig()
                    Task { await appState.reloadRunningCoreIfNeeded() }
                }

                Toggle("严格路由（Strict Route）", isOn: $appState.config.settings.desktopNetwork.tunStrictRoute)
                    .onChange(of: appState.config.settings.desktopNetwork.tunStrictRoute) {
                        appState.persistConfig()
                        Task { await appState.reapplyInboundSettingsIfActive() }
                    }
            }
        }
        .macSettingsForm()
        .onAppear {
            portText = "\(appState.config.settings.desktopNetwork.mixedPort)"
            appState.daemonState = appState.helperManager.queryDaemonState()
        }
        .onDisappear { applyPortChange() }
        .sheet(isPresented: $showBypassEditor) {
            BypassListEditorSheet(appState: appState)
        }
        .confirmationDialog(
            AppStrings.text(.macDaemonRemoveConfirmTitle, language: appState.config.settings.language),
            isPresented: $showRemoveServiceConfirm,
            titleVisibility: .visible
        ) {
            Button(
                AppStrings.text(.macDaemonRemoveConfirmAction, language: appState.config.settings.language),
                role: .destructive
            ) {
                Task { await appState.removePrivilegedService() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text(AppStrings.text(.macDaemonRemoveConfirmMessage, language: appState.config.settings.language))
        }
    }

    private var daemonStatusDotColor: Color {
        switch appState.daemonState {
        case .installed: return TsubasaXPalette.connected(for: colorScheme)
        case .needsUpdate: return TsubasaXPalette.warning(for: colorScheme)
        case .notInstalled, .unavailable: return .secondary
        }
    }

    private var daemonSubtitle: String {
        let lang = appState.config.settings.language
        if appState.daemonState == .installed {
            if appState.helperMode == .privilegedDaemon,
               let ver = appState.helperStatus?.helperVersion,
               !ver.isEmpty
            {
                return "\(AppStrings.text(.macDaemonStatusInstalled, language: lang)) · Helper v\(ver)"
            }
            return AppStrings.text(.macDaemonStatusInstalled, language: lang)
        }
        return appState.daemonState.displayLabel(language: lang)
    }

    private func applyPortChange() {
        let trimmed = portText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let parsed = UInt16(trimmed), parsed >= 1024 else {
            appState.showToast("端口号需为 1024–65535 之间的整数", style: .warning)
            portText = "\(appState.config.settings.desktopNetwork.mixedPort)"
            return
        }
        guard parsed != appState.config.settings.desktopNetwork.mixedPort else { return }
        appState.config.settings.desktopNetwork.mixedPort = parsed
        appState.persistConfig()
        Task { await appState.reloadRunningCoreIfNeeded() }
    }
}

private struct BypassListEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    @State private var rawLines = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("代理绕过列表")
                .font(.headline)
            Text("每行填写一个域名、后缀或 CIDR 网段，开启系统代理时自动直连。")
                .font(.caption)
                .foregroundStyle(.secondary)

            TextEditor(text: $rawLines)
                .font(.system(size: 12.5).monospaced())
                .frame(height: 180)
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 1)
                )

            HStack {
                Button("恢复默认") {
                    rawLines = DesktopNetworkSettings.defaultBypassDomains.joined(separator: "\n")
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") {
                    let entries = rawLines
                        .split(whereSeparator: { $0.isNewline || $0 == "," })
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    appState.config.settings.desktopNetwork.systemProxyBypassDomains = entries
                    appState.persistConfig()
                    if appState.isActive, appState.activeInboundMode == .systemProxy {
                        Task { await appState.reapplyInboundSettingsIfActive() }
                    }
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 420)
        .onAppear {
            rawLines = appState.config.settings.desktopNetwork.systemProxyBypassDomains.joined(separator: "\n")
        }
    }
}

struct UpdateSettingsTab: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var appState: MacAppState

    var body: some View {
        Form {
            Section("关于与更新") {
                HStack(spacing: 12) {
                    MacBrandIconView(size: 44, cornerRadius: 10)
                        .shadow(color: .black.opacity(0.14), radius: 5, y: 2)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("TsubasaX")
                            .font(.system(size: 14, weight: .semibold))
                        Text("版本 \(appState.appVersionString) · Apple Silicon")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                        let shortVer = appState.appShortVersion
                        Text("内核 \(shortVer) · Helper \(appState.helperStatus?.helperVersion ?? shortVer)")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }

                    Spacer()

                    Button(appState.updater.isChecking ? "检查中…" : "检查更新") {
                        appState.updater.checkForUpdates()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
                    .disabled(
                        !appState.updater.canCheckForUpdates
                            || appState.updater.isChecking
                            || appState.updater.isDownloading
                    )
                }
                .padding(.vertical, 4)

                if !appState.updater.isConfigured {
                    MacUpdateStatusView(appState: appState)
                }
            }

            Section("自动更新") {
                Toggle(
                    "自动检查新版本",
                    isOn: Binding(
                        get: { appState.config.settings.desktopPreferences.autoCheckUpdates },
                        set: { val in
                            appState.config.settings.desktopPreferences.autoCheckUpdates = val
                            appState.updater.automaticallyChecksForUpdates = val
                            appState.persistConfig()
                        }
                    )
                )

                if appState.updater.isConfigured {
                    Toggle(
                        "在后台下载更新",
                        isOn: Binding(
                            get: { appState.config.settings.desktopPreferences.autoDownloadUpdates },
                            set: { val in
                                appState.config.settings.desktopPreferences.autoDownloadUpdates = val
                                appState.updater.automaticallyDownloadsUpdates = val
                                appState.persistConfig()
                            }
                        )
                    )
                } else {
                    Text("当前为未签名开源构建，通过 GitHub Releases 检查稳定版并支持应用内校验下载 DMG 安装包。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
        .macSettingsForm()
    }
}

extension View {
    // Matches the Settings design: grouped form, 12.5 pt rows, compact native controls, intrinsic height.
    func macSettingsForm() -> some View {
        formStyle(.grouped)
            .font(.system(size: 12.5))
            .controlSize(.small)
            .fixedSize(horizontal: false, vertical: true)
    }
}
