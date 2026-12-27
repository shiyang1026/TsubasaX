import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacSidebarCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.openSettings) private var openSettings
    let appState: MacAppState
    let appDelegate: MacAppDelegate
    let onToggle: @MainActor () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 15, style: .continuous)
        VStack(alignment: .leading, spacing: 0) {
            windowControlsRow
            brandHeader
            navigationList
            Spacer(minLength: 0)
            settingsEntry
        }
        .frame(width: MacLayout.sidebarWidth)
        .frame(maxHeight: .infinity)
        .background(MacPalette.sidebarFill(scheme, reduceTransparency: reduceTransparency), in: shape)
        .overlay(
            shape.strokeBorder(
                LinearGradient(
                    colors: [
                        Color.white.opacity(scheme == .dark ? 0.22 : 0.90),
                        Color.white.opacity(scheme == .dark ? 0.06 : 0.35),
                    ],
                    startPoint: .top,
                    endPoint: .bottom
                ),
                lineWidth: 0.9
            )
        )
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.26 : 0.07), radius: 12, y: 4)
    }

    private var windowControlsRow: some View {
        HStack {
            Spacer(minLength: 0)
            Button(action: onToggle) {
                Image(systemName: "sidebar.leading")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .frame(width: 22, height: 18)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MacPressableStyle())
            .help("隐藏侧边栏")
            .accessibilityLabel("隐藏侧边栏")
        }
        .padding(.leading, 14)
        .padding(.trailing, 10)
        .padding(.top, 13)
        .padding(.bottom, 15)
        .background(WindowDragRegion())
    }

    private var brandHeader: some View {
        HStack(spacing: 8) {
            MacBrandIconView(size: 26, cornerRadius: 6)
            VStack(alignment: .leading, spacing: 1) {
                Text("TsubasaX")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                HStack(spacing: 4) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 6, height: 6)
                    Text(statusSubtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .lineLimit(1)
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.bottom, 14)
        .allowsHitTesting(false)
    }

    private var statusDotColor: Color {
        appState.lifecycleState == .disconnected
            ? MacPalette.tertiaryText(scheme)
            : TsubasaXPalette.statusColor(for: appState.lifecycleState, colorScheme: scheme)
    }

    private var statusSubtitle: String {
        let stateTitle = appState.lifecycleState.displayTitle(isTCPFallback: appState.isTCPFallback)
        guard appState.isActive else { return stateTitle }
        let inbound = switch appState.activeInboundMode {
        case .tun: "TUN 接管"
        case .systemProxy: "系统代理"
        case .off: "仅本地端口"
        }
        return "\(stateTitle) · \(inbound)"
    }

    private var navigationList: some View {
        VStack(spacing: 3) {
            ForEach(MacNavigationTab.allCases) { tab in
                navigationRow(tab)
            }
        }
        .padding(.horizontal, 8)
    }

    private func navigationRow(_ tab: MacNavigationTab) -> some View {
        let isSelected = appState.activeTab == tab
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        let badge = appState.telemetryStore.activeConnectionsCount
        return Button {
            appState.activeTab = tab
        } label: {
            HStack(spacing: 9) {
                Image(systemName: tab.symbolName)
                    .font(.system(size: 13.5, weight: isSelected ? .semibold : .medium))
                    .foregroundStyle(isSelected ? MacPalette.brand(scheme) : MacPalette.secondaryText(scheme))
                    .frame(width: 18)
                Text(localizedTabTitle(tab))
                    .font(.system(size: 13, weight: isSelected ? .semibold : .regular))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Spacer(minLength: 0)
                if tab == .connections, appState.isActive, badge > 0 {
                    Text("\(badge)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(MacPalette.subtleFill(scheme), in: Capsule())
                }
            }
            .padding(.horizontal, 10)
            .frame(height: 32)
            .background(
                isSelected ? MacPalette.brand(scheme).opacity(scheme == .dark ? 0.20 : 0.12) : .clear,
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var settingsEntry: some View {
        Button {
            appDelegate.prepareForSettingsPresentation()
            openSettings()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "gearshape")
                    .font(.system(size: 11.5))
                Text("\(AppStrings.text(.navSettings, language: appState.config.settings.language))…")
                    .font(.system(size: 12))
                Spacer()
                Text("⌘,")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
            .foregroundStyle(MacPalette.secondaryText(scheme))
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func localizedTabTitle(_ tab: MacNavigationTab) -> String {
        let lang = appState.config.settings.language
        switch tab {
        case .overview: return AppStrings.text(.navOverview, language: lang)
        case .policies: return AppStrings.text(.navNodes, language: lang)
        case .machines: return AppStrings.text(.navMachines, language: lang)
        case .connections: return AppStrings.text(.navConnections, language: lang)
        case .rules, .logs: return tab.title
        }
    }
}
