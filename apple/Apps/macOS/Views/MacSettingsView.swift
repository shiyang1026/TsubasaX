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

    var body: some View {
        Form {
            Section {
                Picker("外观", selection: $appState.config.settings.theme) {
                    ForEach(ThemePreference.allCases) { item in
                        Text(item.displayTitle).tag(item)
                    }
                }
                .onChange(of: appState.config.settings.theme) { appState.persistConfig() }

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
        }
        .macSettingsForm()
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

            Section("TUN 增强模式") {
                HStack {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("后台特权服务")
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
                    switch appState.daemonState {
                    case .requiresApproval:
                        Button("前往批准") {
                            appState.helperManager.openLoginItemsSettings()
                        }
                    case .notRegistered:
                        Button("启用服务") {
                            Task { await appState.enablePrivilegedServiceAndRetry() }
                        }
                    case .enabled:
                        Button("移除服务", role: .destructive) {
                            showRemoveServiceConfirm = true
                        }
                    case .notFound:
                        Text("不可用")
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
            "确认移除后台特权服务？",
            isPresented: $showRemoveServiceConfirm,
            titleVisibility: .visible
        ) {
            Button("停止代理并移除服务", role: .destructive) {
                Task { await appState.removePrivilegedService() }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("将停止代理核心、恢复系统网络设置，并注销后台特权服务与开机启动。移除后可直接将应用移入废纸篓卸载。")
        }
    }

    private var daemonStatusDotColor: Color {
        switch appState.daemonState {
        case .enabled: return TsubasaXPalette.connected(for: colorScheme)
        case .requiresApproval: return TsubasaXPalette.warning(for: colorScheme)
        case .notRegistered, .notFound: return .secondary
        }
    }

    private var daemonSubtitle: String {
        if appState.daemonState == .enabled {
            let ver = appState.helperStatus?.helperVersion ?? "0.1.0"
            return "运行中 · Helper v\(ver)"
        }
        return appState.daemonState.displayLabel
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

struct DNSAndCoreSettingsTab: View {
    @Bindable var appState: MacAppState
    @State private var directServerText = ""
    @FocusState private var isDirectServerFocused: Bool

    var body: some View {
        Form {
            Section("DNS 解析") {
                Toggle(
                    "启用 FakeIP 加速",
                    isOn: Binding(
                        get: { !appState.config.settings.dns.disableFakeIP },
                        set: { enabled in
                            appState.config.settings.dns.disableFakeIP = !enabled
                            appState.persistConfig()
                            Task { await appState.reloadRunningCoreIfNeeded() }
                        }
                    )
                )

                Toggle("启用 IPv6 解析", isOn: $appState.config.settings.dns.enableIPv6)
                    .onChange(of: appState.config.settings.dns.enableIPv6) {
                        appState.persistConfig()
                        Task { await appState.reapplyInboundSettingsIfActive() }
                    }

                Picker("远程 DNS", selection: $appState.config.settings.dns.remoteProtocol) {
                    ForEach(RemoteDNSProtocol.allCases) { proto in
                        Text("\(proto.displayName) · \(appState.config.settings.dns.remoteServer)")
                            .tag(proto)
                    }
                }
                .onChange(of: appState.config.settings.dns.remoteProtocol) {
                    appState.persistConfig()
                    Task { await appState.reloadRunningCoreIfNeeded() }
                }

                LabeledContent("直连 DNS") {
                    TextField("", text: $directServerText, prompt: Text("223.5.5.5"))
                        .textFieldStyle(.roundedBorder)
                        .multilineTextAlignment(.trailing)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 140)
                        .focused($isDirectServerFocused)
                        .onSubmit { applyDirectServerChange() }
                        .onChange(of: isDirectServerFocused) { _, focused in
                            if !focused { applyDirectServerChange() }
                        }
                }
            }

            Section("维护") {
                Picker("日志级别", selection: $appState.config.settings.logLevel) {
                    Text("警告").tag("warn")
                    Text("信息").tag("info")
                    Text("错误").tag("error")
                    Text("调试").tag("debug")
                }
                .onChange(of: appState.config.settings.logLevel) {
                    appState.persistConfig()
                    Task { await appState.reloadRunningCoreIfNeeded() }
                }

                Picker("规则集自动更新", selection: $appState.config.settings.rulesetCadence) {
                    Text("每周").tag(RulesetCadence.weekly)
                    Text("每日").tag(RulesetCadence.daily)
                    Text("仅手动").tag(RulesetCadence.manual)
                }
                .onChange(of: appState.config.settings.rulesetCadence) {
                    appState.persistConfig()
                }

                HStack {
                    Text("网络与诊断")
                    Spacer()
                    Button("修复网络") {
                        Task { await appState.repairNetwork() }
                    }
                    Button("导出诊断包…") {
                        appState.exportDiagnosticBundle()
                    }
                }
            }
        }
        .macSettingsForm()
        .onAppear { directServerText = appState.config.settings.dns.directServer }
        .onDisappear { applyDirectServerChange() }
    }

    private func applyDirectServerChange() {
        let trimmed = directServerText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            directServerText = appState.config.settings.dns.directServer
            return
        }
        guard trimmed != appState.config.settings.dns.directServer else { return }
        appState.config.settings.dns.directServer = trimmed
        appState.persistConfig()
        Task { await appState.reloadRunningCoreIfNeeded() }
    }
}

struct UpdateSettingsTab: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var appState: MacAppState

    var body: some View {
        Form {
            Section {
                HStack(spacing: 12) {
                    MacBrandIconView(size: 44, cornerRadius: 10)
                        .shadow(color: .black.opacity(0.14), radius: 5, y: 2)

                    VStack(alignment: .leading, spacing: 2) {
                        Text("TsubasaX")
                            .font(.system(size: 14, weight: .semibold))
                        Text("版本 \(appState.appVersionString) · Apple Silicon")
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(.secondary)
                        Text("内核 0.1.0 · Helper \(appState.helperStatus?.helperVersion ?? "0.1.0")")
                            .font(.system(size: 10.5).monospacedDigit())
                            .foregroundStyle(.tertiary)
                    }

                    Spacer()

                    Button("检查更新") {
                        appState.updater.checkForUpdates()
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
                    .disabled(!appState.updater.isConfigured)
                }
                .padding(.vertical, 4)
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

extension RemoteDNSProtocol {
    var displayName: String {
        switch self {
        case .doh: return "DoH"
        case .dot: return "DoT"
        case .doq: return "DoQ"
        }
    }
}
