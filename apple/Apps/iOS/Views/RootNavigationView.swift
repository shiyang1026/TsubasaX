import OroDesignSystem
import OroShared
import SwiftUI

struct RootNavigationView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    var body: some View {
        @Bindable var state = appState

        Group {
            if horizontalSizeClass == .regular {
                RegularSplitNavigationView(selection: $state.selectedTab)
            } else {
                CompactTabNavigationView(selection: $state.selectedTab)
            }
        }
        .tint(OroPalette.brand(for: colorScheme))
        .onChange(of: appState.selectedTab) { _, newTab in
            if newTab == .observability {
                Task { await appState.refreshObservabilityNow() }
            }
        }
        .sheet(isPresented: $state.showVPNAuthorizationSheet) {
            VPNAuthorizationSheet()
                .environment(appState)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        }
        .confirmationDialog(
            appState.pendingExternalImport?.title ?? "确认导入",
            isPresented: pendingImportBinding,
            titleVisibility: .visible,
            presenting: appState.pendingExternalImport
        ) { pending in
            Button("确认导入") {
                Task { await appState.confirmExternalImport(pending) }
            }
            Button("取消", role: .cancel) {
                appState.pendingExternalImport = nil
            }
        } message: { pending in
            Text(pending.message)
        }
    }

    private var pendingImportBinding: Binding<Bool> {
        Binding(
            get: { appState.pendingExternalImport != nil },
            set: { presented in
                if !presented {
                    appState.pendingExternalImport = nil
                }
            }
        )
    }
}

private struct RegularSplitNavigationView: View {
    @Environment(AppState.self) private var appState
    @Binding var selection: RootTab

    private var sidebarSelection: Binding<RootTab?> {
        Binding(
            get: { selection },
            set: { newValue in
                if let newValue {
                    selection = newValue
                }
            }
        )
    }

    var body: some View {
        NavigationSplitView {
            List(RootTab.allCases, selection: sidebarSelection) { tab in
                Label(tab.title, systemImage: tab.symbolName)
                    .tag(tab)
            }
            .safeAreaInset(edge: .bottom) {
                if appState.isTunnelActive || appState.isTransitioning {
                    FloatingTunnelBar()
                        .padding(.horizontal, OroSpacing.md)
                        .padding(.bottom, OroSpacing.sm)
                }
            }
            .navigationTitle("Oro Proxy")
            .navigationSplitViewColumnWidth(min: 220, ideal: 260)
        } detail: {
            tabContent(for: selection)
        }
        .navigationSplitViewStyle(.balanced)
    }

    @ViewBuilder
    private func tabContent(for tab: RootTab) -> some View {
        switch tab {
        case .home:
            HomeView()
        case .nodes:
            NodesView()
        case .observability:
            ObservabilityView()
        case .settings:
            SettingsView()
        }
    }
}

private struct CompactTabNavigationView: View {
    @Binding var selection: RootTab

    var body: some View {
        TabView(selection: $selection) {
            HomeView()
                .tabItem { Label(RootTab.home.title, systemImage: RootTab.home.symbolName) }
                .tag(RootTab.home)

            NodesView()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    FloatingTunnelBarContainer()
                }
                .tabItem { Label(RootTab.nodes.title, systemImage: RootTab.nodes.symbolName) }
                .tag(RootTab.nodes)

            ObservabilityView()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    FloatingTunnelBarContainer()
                }
                .tabItem {
                    Label(RootTab.observability.title, systemImage: RootTab.observability.symbolName)
                }
                .tag(RootTab.observability)

            SettingsView()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    FloatingTunnelBarContainer()
                }
                .tabItem { Label(RootTab.settings.title, systemImage: RootTab.settings.symbolName) }
                .tag(RootTab.settings)
        }
        .oroTabBarMinimizeOnScroll()
    }
}

private struct FloatingTunnelBarContainer: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = appState.selectedTab != .home && (appState.isTunnelActive || appState.isTransitioning)
        Group {
            if visible {
                FloatingTunnelBar()
                    .padding(.horizontal, OroSpacing.lg)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84), value: visible)
    }
}

private struct FloatingTunnelBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var toggleTapCounter = 0

    var body: some View {
        let statusTint = effectiveStatusTint
        HStack(spacing: 10) {
            Button {
                appState.selectedTab = .home
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: appState.lifecycleState.symbolName(
                        isTCPFallback: appState.telemetry.isTCPFallbackActive
                    ))
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(statusTint)
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(appState.lifecycleState.displayTitle(
                            isTCPFallback: appState.telemetry.isTCPFallbackActive
                        ))
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                        Text(subtitleText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                            .lineLimit(1)
                    }
                    Spacer(minLength: OroSpacing.sm)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                toggleTapCounter += 1
                Task { await appState.toggleConnection() }
            } label: {
                Group {
                    if appState.isTransitioning {
                        ProgressView()
                            .controlSize(.mini)
                            .tint(.white)
                    } else {
                        Image(systemName: appState.isTunnelActive ? "stop.fill" : "play.fill")
                            .font(.caption.weight(.bold))
                            .contentTransition(.symbolEffect(.replace))
                    }
                }
                .frame(width: 32, height: 32)
            }
            .buttonStyle(.borderedProminent)
            .tint(statusTint)
            .clipShape(Circle())
            .disabled(appState.isTransitioning)
            .sensoryFeedback(.impact(weight: .medium), trigger: toggleTapCounter)
            .accessibilityLabel(appState.isTunnelActive ? "断开代理" : "连接代理")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, OroSpacing.sm)
        .oroFloatingGlass(interactive: true)
    }

    private var effectiveStatusTint: Color {
        if appState.lifecycleState == .connected, appState.telemetry.isTCPFallbackActive {
            return OroPalette.warning(for: colorScheme)
        }
        return OroPalette.statusColor(for: appState.lifecycleState, colorScheme: colorScheme)
    }

    private var subtitleText: String {
        let outbound = OutboundDisplayName.displayName(for: appState.currentSelectedDefaultOutbound)
        if appState.isTunnelActive, let latest = appState.telemetry.latestTrafficSample {
            let down = ByteRateFormatter.formatDecimalRate(latest.downloadBytesPerSec)
            return "\(outbound) · ↓\(down)"
        }
        return outbound
    }
}
