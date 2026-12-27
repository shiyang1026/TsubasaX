import AppKit
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MenuBarPopoverView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.openSettings) private var openSettings
    @Environment(\.openWindow) private var openWindow
    let appState: MacAppState
    let telemetry: MacTelemetryStore
    let appDelegate: MacAppDelegate

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            header
            MacInlineSegmented(
                options: OutboundMode.allCases,
                selection: appState.activeOutboundMode,
                fillsWidth: true,
                title: \.shortTitle,
                onSelect: { mode in
                    Task { await appState.switchOutboundMode(mode) }
                }
            )
            VStack(spacing: 2) {
                toggleRow(
                    symbol: "network",
                    title: "设为系统代理",
                    isOn: appState.isActive && appState.activeInboundMode == .systemProxy
                ) { enabled in
                    Task { await appState.switchInboundMode(enabled ? .systemProxy : .off) }
                }
                toggleRow(
                    symbol: "shield.lefthalf.filled",
                    title: "TUN 增强模式",
                    isOn: appState.isActive && appState.activeInboundMode == .tun
                ) { enabled in
                    Task { await appState.switchInboundMode(enabled ? .tun : .systemProxy) }
                }
                defaultOutboundRow
            }
            quickActions
            footer
        }
        .padding(14)
        .frame(width: 280)
        .background(panelFill)
        .onAppear { appState.isMenuBarPopoverOpen = true }
        .onDisappear { appState.isMenuBarPopoverOpen = false }
    }

    private var panelFill: Color {
        scheme == .dark
            ? Color(red: 0.11, green: 0.125, blue: 0.155).opacity(0.94)
            : Color(red: 0.97, green: 0.98, blue: 0.995).opacity(0.96)
    }

    private var header: some View {
        HStack(spacing: 10) {
            MacBrandIconView(size: 28, cornerRadius: 7)
            VStack(alignment: .leading, spacing: 1.5) {
                Text("TsubasaX")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                if appState.isActive {
                    if appState.config.isMeshOnlyMode {
                        Text("仅组网（直连上网）")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                    } else {
                        HStack(spacing: 6) {
                            Text("↓\(DesktopByteFormat.rate(telemetry.downloadRate))")
                                .foregroundStyle(MacPalette.downloadChart(scheme))
                            Text("↑\(DesktopByteFormat.rate(telemetry.uploadRate))")
                                .foregroundStyle(MacPalette.uploadChart(scheme))
                        }
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .lineLimit(1)
                    }
                } else {
                    Text(
                        appState.config.isMeshOnlyMode
                            ? "仅组网（直连上网）"
                            : appState.lifecycleState.displayTitle(isTCPFallback: appState.isTCPFallback)
                    )
                    .font(.system(size: 10.5))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                }
            }
            Spacer(minLength: 4)
            MacToggleSwitch(
                label: "代理总开关",
                isOn: appState.isActive,
                metrics: .large,
                onTint: MacPalette.connected(scheme)
            ) { shouldRun in
                Task {
                    if shouldRun {
                        await appState.startProxy()
                    } else {
                        await appState.stopProxy()
                    }
                }
            }
            .disabled(appState.isTransitioning || (!appState.isActive && !appState.config.canStartCore))
        }
    }

    private func toggleRow(
        symbol: String,
        title: String,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 12))
                .foregroundStyle(isOn ? MacPalette.brand(scheme) : MacPalette.secondaryText(scheme))
                .frame(width: 16)
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(MacPalette.primaryText(scheme))
            Spacer()
            MacToggleSwitch(label: title, isOn: isOn, onToggle: onToggle)
                .disabled(!appState.isActive || appState.isTransitioning)
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
    }

    private var defaultOutboundRow: some View {
        let group = appState.groups.first(where: { $0.tag == TsubasaXConstants.groupDefault })
        let members = group?.all ?? MacOutboundNaming.defaultMembers(
            for: TsubasaXConstants.groupDefault,
            activeNodes: appState.config.activeNodes
        )
        let selected = appState.defaultGroupSelectedLabel
        let resolved = appState.resolvedDefaultNodeName
        let delay = MacOutboundNaming.delay(for: selected, groupTag: TsubasaXConstants.groupDefault, appState: appState)

        return Menu {
            ForEach(members, id: \.self) { member in
                Button {
                    Task {
                        await appState.selectGroupMember(groupTag: TsubasaXConstants.groupDefault, memberTag: member)
                    }
                } label: {
                    if member == selected {
                        Label(MacOutboundNaming.display(member), systemImage: "checkmark")
                    } else {
                        Text(MacOutboundNaming.display(member))
                    }
                }
            }
        } label: {
            HStack(spacing: 8) {
                Image(systemName: "bolt.horizontal")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MacPalette.brand(scheme))
                    .frame(width: 16)
                Text("默认出口")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Spacer()
                Text(MacOutboundNaming.display(resolved))
                    .font(.system(size: 12))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
                if let delay, delay > 0 {
                    Text("\(delay) ms")
                        .font(.system(size: 11, weight: .semibold).monospacedDigit())
                        .foregroundStyle(MacPalette.latency(delay, scheme))
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
            .padding(.horizontal, 6)
            .frame(height: 28)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
    }
}

extension MenuBarPopoverView {
    private var quickActions: some View {
        let port = appState.resolvedMixedAddr.split(separator: ":").last.map(String.init) ?? "7890"
        return VStack(spacing: 1) {
            MenuBarActionRow(symbol: "terminal", title: "复制终端代理命令", trailing: ":\(port)") {
                appState.copyShellExportCommand()
            }
            MenuBarActionRow(symbol: "arrow.clockwise", title: "刷新订阅", trailing: nil) {
                Task { await appState.refreshAllSubscriptions() }
            }
            MenuBarActionRow(symbol: "wrench.and.screwdriver", title: "修复网络", trailing: nil) {
                Task { await appState.repairNetwork() }
            }
        }
        .padding(.top, 2)
    }

    private var footer: some View {
        HStack {
            footerButton("macwindow", "主窗口") {
                if !appDelegate.showMainWindow() {
                    openWindow(id: "main")
                }
            }
            Spacer()
            footerButton("gearshape", "设置") {
                appDelegate.prepareForSettingsPresentation()
                openSettings()
            }
            Spacer()
            footerButton("power", "退出") {
                NSApp.terminate(nil)
            }
        }
        .padding(.top, 2)
    }

    private func footerButton(_ symbol: String, _ title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(MacPalette.secondaryText(scheme))
            .padding(.horizontal, 6)
            .frame(height: 24)
            .contentShape(Rectangle())
        }
        .buttonStyle(MacPressableStyle())
    }
}

private struct MenuBarActionRow: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let symbol: String
    let title: String
    let trailing: String?
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12.5))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Spacer()
                if let trailing {
                    Text(trailing)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }
            }
            .padding(.horizontal, 6)
            .frame(height: 26)
            .background(
                isHovered ? MacPalette.subtleFill(scheme) : .clear,
                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
