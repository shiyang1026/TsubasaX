import OroDesignSystem
import OroShared
import SwiftUI

struct SettingsTabView: View {
    @Environment(AppState.self) private var appState
    @State private var showClearConfirmation = false

    var body: some View {
        NavigationStack {
            Form {
                if appState.hasPendingConfigChanges, appState.isTunnelActive {
                    Section {
                        OroNoticeBanner(
                            style: .warning,
                            title: "网络或规则配置已变更",
                            message: "点击重新连接以将最新配置下发至隧道扩展。",
                            actionTitle: "立即重连应用"
                        ) {
                            Task { await appState.reconnectToApplyChanges() }
                        }
                    }
                }
                rulesSection
                dnsAndIPv6Section
                mobileNetworkSection
                appearanceAndDiagnosticsSection
                aboutAndCleanSection
            }
            .navigationTitle("设置")
            .confirmationDialog(
                "确认清除 VPN 配置与全部本地数据？",
                isPresented: $showClearConfirmation,
                titleVisibility: .visible
            ) {
                Button("清除并重置", role: .destructive) {
                    Task { await appState.clearAllLocalDataAndVPN() }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("将移除系统“设置 -> VPN”中的 Oro Proxy 配置，并彻底删除全部节点、订阅、规则缓存与 Keychain 凭据。")
            }
        }
    }

    private var rulesetCadenceBinding: Binding<RulesetCadence> {
        Binding(
            get: { appState.config.settings.rulesetCadence },
            set: { val in
                appState.config.settings.rulesetCadence = val
                appState.saveConfig()
            }
        )
    }

    private var fakeIPBinding: Binding<Bool> {
        Binding(
            get: { !appState.config.settings.dns.disableFakeIP },
            set: { enabled in
                appState.config.settings.dns.disableFakeIP = !enabled
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var ipv6Binding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.dns.enableIPv6 },
            set: { val in
                appState.config.settings.dns.enableIPv6 = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var remoteProtocolBinding: Binding<RemoteDNSProtocol> {
        Binding(
            get: { appState.config.settings.dns.remoteProtocol },
            set: { newProto in
                appState.config.settings.dns.remoteProtocol = newProto
                let cur = appState.config.settings.dns.remoteServer
                if newProto == .doq, cur.isEmpty || cur == "1.1.1.1" {
                    appState.config.settings.dns.remoteServer = "dns.adguard-dns.com"
                } else if newProto != .doq, cur == "dns.adguard-dns.com" {
                    appState.config.settings.dns.remoteServer = "1.1.1.1"
                }
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var directProtocolBinding: Binding<DirectDNSProtocol> {
        Binding(
            get: { appState.config.settings.dns.directProtocol },
            set: { val in
                appState.config.settings.dns.directProtocol = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var tunStackBinding: Binding<IOSTUNStack> {
        Binding(
            get: { appState.config.settings.mobileNetwork.tunStack },
            set: { val in
                appState.config.settings.mobileNetwork.tunStack = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var conservativeMTUBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.conservativeMTU },
            set: { val in
                appState.config.settings.mobileNetwork.conservativeMTU = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var includeAllNetworksBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.includeAllNetworks },
            set: { val in
                appState.config.settings.mobileNetwork.includeAllNetworks = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var excludeLocalNetworksBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.excludeLocalNetworks },
            set: { val in
                appState.config.settings.mobileNetwork.excludeLocalNetworks = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
    }

    private var excludeAPNsBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mobileNetwork.excludeAPNs },
            set: { val in
                appState.config.settings.mobileNetwork.excludeAPNs = val
                appState.saveConfig(requiresReconnect: true)
            }
        )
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
}

extension SettingsTabView {
    private var rulesSection: some View {
        Section {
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

            Picker("规则集更新周期", selection: rulesetCadenceBinding) {
                Text("手动").tag(RulesetCadence.manual)
                Text("每天").tag(RulesetCadence.daily)
                Text("每周").tag(RulesetCadence.weekly)
            }

            ForEach(appState.rulesets) { rec in
                rulesetRow(rec)
            }

            Button {
                Task { await appState.updateAllRulesets() }
            } label: {
                HStack {
                    Label(
                        appState.isUpdatingRulesets ? "正在校验并更新 .srs 规则集…" : "立即更新 .srs 规则集",
                        systemImage: "arrow.triangle.2.circlepath"
                    )
                    Spacer()
                    if appState.isUpdatingRulesets {
                        ProgressView()
                    }
                }
            }
            .disabled(appState.isUpdatingRulesets)
        } header: {
            Text("规则与分流")
        } footer: {
            let cached = ByteRateFormatter.formatBytes(appState.rulesetCachedBytes)
            let budget = ByteRateFormatter.formatBytes(OroConstants.maxRulesetCacheBytes)
            Text("当前 .srs 规则集占用 \(cached) / \(budget)；左滑已更新的规则集可回滚至上一版本。")
        }
    }

    private func rulesetRow(_ rec: RulesetRecord) -> some View {
        let isDownloaded = rec.size > 0 && rec.updatedAt > Date(timeIntervalSince1970: 0)
        return VStack(alignment: .leading, spacing: 3) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Text(rec.tag)
                        .font(.subheadline)
                    Text(
                        isDownloaded
                            ? "\(rec.origin) · \(ByteRateFormatter.formatBytes(UInt64(max(0, rec.size))))"
                            : "未下载"
                    )
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                }
                Spacer()
                if let err = rec.lastError, !err.isEmpty {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                } else if isDownloaded {
                    Text(rec.updatedAt.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                } else {
                    Text("未下载")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }
            if let err = rec.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }
        }
        .swipeActions(edge: .trailing) {
            if appState.rulesetBackupTags.contains(rec.tag) {
                Button("回滚") {
                    _ = appState.rollbackRuleset(tag: rec.tag)
                }
                .tint(.orange)
            }
        }
    }

    private var dnsAndIPv6Section: some View {
        Section {
            Toggle("启用 FakeIP", isOn: fakeIPBinding)
            Toggle("启用 IPv6 代理", isOn: ipv6Binding)

            Picker("远程 DNS 协议", selection: remoteProtocolBinding) {
                Text("DoH").tag(RemoteDNSProtocol.doh)
                Text("DoT").tag(RemoteDNSProtocol.dot)
                Text("DoQ").tag(RemoteDNSProtocol.doq)
            }

            Picker("直连 DNS 协议", selection: directProtocolBinding) {
                Text("DoH").tag(DirectDNSProtocol.doh)
                Text("DoT").tag(DirectDNSProtocol.dot)
                Text("UDP").tag(DirectDNSProtocol.udp)
                Text("系统本地").tag(DirectDNSProtocol.local)
            }

            NavigationLink {
                AdvancedDNSSettingsView()
            } label: {
                LabeledContent("高级 DNS 与测速配置") {
                    Text(appState.config.settings.dns.remoteServer)
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        } header: {
            Text("DNS 与 IPv6")
        } footer: {
            Text("关闭 IPv6 代理时，隧道仍会接管默认 IPv6 路由并即时拒绝，防止经物理网卡直连泄漏。")
        }
    }

    private var mobileNetworkSection: some View {
        Section {
            Picker("TUN 协议栈", selection: tunStackBinding) {
                Text("System（推荐）").tag(IOSTUNStack.system)
                Text("gVisor（兼容）").tag(IOSTUNStack.gvisor)
            }

            Toggle("弱网兼容 MTU（1280）", isOn: conservativeMTUBinding)
            Toggle("接管全部网络（includeAllNetworks）", isOn: includeAllNetworksBinding)

            if appState.config.settings.mobileNetwork.includeAllNetworks {
                Toggle("放行局域网（AirPlay / AirDrop）", isOn: excludeLocalNetworksBinding)
                Toggle("放行 Apple 推送（APNs）", isOn: excludeAPNsBinding)
            }

            Toggle("按需自动重连（On-Demand）", isOn: onDemandBinding)
        } header: {
            Text("移动网络与兼容性")
        } footer: {
            Text(
                "修改网络参数后需重新连接生效；开启 includeAllNetworks 时协议栈会自动回落为 gVisor。"
                    + "若 Safari 出现分流冲突，请在系统 Wi-Fi/蜂窝设置中关闭"
                    + "“限制 IP 地址跟踪”或 iCloud 专用代理；连接校园/酒店认证 Wi-Fi（Captive Portal）期间请先暂停隧道。"
            )
        }
    }

    private var appearanceAndDiagnosticsSection: some View {
        Section("外观与故障排查") {
            Picker("外观主题", selection: themeBinding) {
                ForEach(ThemePreference.allCases) { item in
                    Text(item.displayTitle).tag(item)
                }
            }

            if appState.isTunnelActive {
                Button {
                    Task { await appState.triggerMemoryReclaim() }
                } label: {
                    Label("立即回收扩展内存", systemImage: "memorychip")
                }
                Button {
                    Task { await appState.triggerNetworkReset() }
                } label: {
                    Label("重置底层网络连接", systemImage: "arrow.clockwise")
                }
            }

            if let url = appState.exportedDiagnosticURL {
                ShareLink(item: url) {
                    Label("分享脱敏诊断包（<= 20 MiB）", systemImage: "square.and.arrow.up")
                }
                Button {
                    Task { await appState.exportDiagnosticBundleAsync() }
                } label: {
                    Label(
                        appState.isExportingDiagnostic ? "正在重新生成…" : "重新生成最新诊断包",
                        systemImage: "arrow.clockwise"
                    )
                }
                .disabled(appState.isExportingDiagnostic)
            } else {
                Button {
                    Task { await appState.exportDiagnosticBundleAsync() }
                } label: {
                    Label(
                        appState.isExportingDiagnostic ? "正在生成脱敏诊断包…" : "导出脱敏诊断包",
                        systemImage: "doc.zipper"
                    )
                }
                .disabled(appState.isExportingDiagnostic)
            }
        }
    }

    private var aboutAndCleanSection: some View {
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

            Button(role: .destructive) {
                showClearConfirmation = true
            } label: {
                Label("清除 VPN 配置及本地数据", systemImage: "trash")
            }
            .disabled(appState.isBusy)
        }
    }

    private var appVersionDisplay: String {
        let short = Bundle.main.infoDictionary?["CFBundleShortVersionString"] as? String ?? "0.1.0"
        let build = Bundle.main.infoDictionary?["CFBundleVersion"] as? String ?? "1"
        return "\(short) (\(build))"
    }
}
