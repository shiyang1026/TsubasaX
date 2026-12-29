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
        VStack(alignment: .leading, spacing: 10) {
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

            controlsCard

            quickActions

            Rectangle()
                .fill(MacPalette.separator(scheme))
                .frame(height: 0.5)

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
            ? Color(red: 0.11, green: 0.125, blue: 0.155).opacity(0.95)
            : Color(red: 0.975, green: 0.980, blue: 0.992).opacity(0.97)
    }

    private var header: some View {
        HStack(spacing: 10) {
            MacBrandIconView(size: 30, cornerRadius: 7.5)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text("TsubasaX")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                    if appState.isActive, let indicator = appState.channelIndicator {
                        MacCapabilityTag(text: indicator.title, tint: indicator.tint(for: scheme))
                    }
                }
                statusSubtitle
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

    @ViewBuilder
    private var statusSubtitle: some View {
        if appState.isActive {
            if appState.config.isMeshOnlyMode {
                statusDotLine("仅组网（直连上网）", tint: MacPalette.connected(scheme))
            } else {
                HStack(spacing: 8) {
                    rateItem(
                        symbol: "arrow.down",
                        text: DesktopByteFormat.rate(telemetry.downloadRate),
                        tint: MacPalette.downloadChart(scheme)
                    )
                    rateItem(
                        symbol: "arrow.up",
                        text: DesktopByteFormat.rate(telemetry.uploadRate),
                        tint: MacPalette.uploadChart(scheme)
                    )
                }
                .lineLimit(1)
            }
        } else {
            let label = appState.config.isMeshOnlyMode
                ? "仅组网（直连上网）"
                : appState.lifecycleState.displayTitle(isTCPFallback: appState.isTCPFallback)
            let dotTint = appState.isTransitioning ? MacPalette.brand(scheme) : MacPalette.tertiaryText(scheme)
            statusDotLine(label, tint: dotTint)
        }
    }

    private func rateItem(symbol: String, text: String, tint: Color) -> some View {
        HStack(spacing: 2) {
            Image(systemName: symbol)
                .font(.system(size: 8.5, weight: .bold))
                .foregroundStyle(tint)
            Text(verbatim: text)
                .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .contentTransition(.numericText())
        }
    }

    private func statusDotLine(_ text: String, tint: Color) -> some View {
        HStack(spacing: 5) {
            Circle()
                .fill(tint)
                .frame(width: 6, height: 6)
            Text(text)
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .lineLimit(1)
        }
    }

    private var controlsCard: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        return VStack(spacing: 0) {
            toggleRow(
                symbol: "network",
                title: "设为系统代理",
                isOn: appState.isActive && appState.activeInboundMode == .systemProxy
            ) { enabled in
                Task { await appState.switchInboundMode(enabled ? .systemProxy : .off) }
            }
            insetDivider
            toggleRow(
                symbol: "shield.lefthalf.filled",
                title: "TUN 增强模式",
                isOn: appState.isActive && appState.activeInboundMode == .tun
            ) { enabled in
                Task { await appState.switchInboundMode(enabled ? .tun : .systemProxy) }
            }
            insetDivider
            MenuBarOutboundRow(appState: appState)
        }
        .background(MacPalette.insetFill(scheme), in: shape)
        .overlay(shape.strokeBorder(MacPalette.separator(scheme), lineWidth: 0.6))
    }

    private var insetDivider: some View {
        Rectangle()
            .fill(MacPalette.separator(scheme).opacity(0.75))
            .frame(height: 0.5)
            .padding(.leading, 32)
    }

    private func toggleRow(
        symbol: String,
        title: String,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isOn ? MacPalette.brand(scheme) : MacPalette.secondaryText(scheme))
                .frame(width: 16)
            Text(title)
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(MacPalette.primaryText(scheme))
            Spacer(minLength: 6)
            MacToggleSwitch(label: title, isOn: isOn, onToggle: onToggle)
                .disabled(!appState.isActive || appState.isTransitioning)
        }
        .padding(.horizontal, 10)
        .frame(height: 31)
    }
}

extension MenuBarPopoverView {
    private var quickActions: some View {
        let rawPort = appState.resolvedMixedAddr.split(separator: ":").last.map(String.init) ?? "7890"
        let port = MacPortDisplay.formatPort(rawPort)
        return VStack(spacing: 2) {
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
    }

    private var footer: some View {
        HStack(spacing: 4) {
            MenuBarFooterButton(symbol: "macwindow", title: "主窗口") {
                if !appDelegate.showMainWindow() {
                    openWindow(id: "main")
                }
            }
            Spacer(minLength: 0)
            MenuBarFooterButton(symbol: "gearshape", title: "设置") {
                appDelegate.prepareForSettingsPresentation()
                openSettings()
            }
            Spacer(minLength: 0)
            MenuBarFooterButton(symbol: "power", title: "退出", isDestructive: false) {
                NSApp.terminate(nil)
            }
        }
    }
}

private struct MenuBarOutboundRow: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let appState: MacAppState

    var body: some View {
        let group = appState.groups.first(where: { $0.tag == TsubasaXConstants.groupDefault })
        let members = group?.all ?? MacOutboundNaming.defaultMembers(
            for: TsubasaXConstants.groupDefault,
            activeNodes: appState.config.activeNodes
        )
        let selected = appState.defaultGroupSelectedLabel
        let resolved = appState.resolvedDefaultNodeName
        let delay = MacOutboundNaming.delay(for: selected, groupTag: TsubasaXConstants.groupDefault, appState: appState)

        Menu {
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
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MacPalette.brand(scheme))
                    .frame(width: 16)
                Text("默认出口")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Spacer(minLength: 6)
                Text(MacOutboundNaming.display(resolved))
                    .font(.system(size: 11.5))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
                    .truncationMode(.tail)
                if let delay, delay > 0 {
                    let tier = LatencyTier.classify(delay)
                    HStack(spacing: 2.5) {
                        Image(systemName: tier.symbolName)
                            .font(.system(size: 8, weight: .semibold))
                        Text(verbatim: "\(String(delay)) ms")
                            .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                    }
                    .foregroundStyle(MacPalette.latency(delay, scheme))
                    .fixedSize(horizontal: true, vertical: false)
                }
                Image(systemName: "chevron.right")
                    .font(.system(size: 9, weight: .semibold))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
            .padding(.horizontal, 10)
            .frame(height: 31)
            .background(isHovered ? MacPalette.subtleFill(scheme) : .clear)
            .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .onHover { isHovered = $0 }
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
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        Button(action: action) {
            HStack(spacing: 8) {
                Image(systemName: symbol)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(isHovered ? MacPalette.primaryText(scheme) : MacPalette.secondaryText(scheme))
                    .frame(width: 16)
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Spacer(minLength: 6)
                if let trailing {
                    Text(verbatim: trailing)
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(MacPalette.subtleFill(scheme), in: Capsule())
                }
            }
            .padding(.horizontal, 8)
            .frame(height: 28)
            .background(isHovered ? MacPalette.subtleFill(scheme) : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}

private struct MenuBarFooterButton: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let symbol: String
    let title: String
    var isDestructive = false
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 11))
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(
                isHovered
                    ? (isDestructive ? MacPalette.danger(scheme) : MacPalette.primaryText(scheme))
                    : MacPalette.secondaryText(scheme)
            )
            .padding(.horizontal, 8)
            .frame(height: 25)
            .background(isHovered ? MacPalette.subtleFill(scheme) : .clear, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }
}
