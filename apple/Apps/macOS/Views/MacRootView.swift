import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

extension Notification.Name {
    static let toggleMacSidebar = Notification.Name("io.github.shiyang1026.tsubasax.toggleMacSidebar")
}

// Shared with page headers so a collapsed sidebar can be reopened from any page.
@Observable
@MainActor
final class MacShellState {
    var isSidebarExpanded = true
    @ObservationIgnored var onToggleSidebar: @MainActor () -> Void = {}

    func toggleSidebar() {
        onToggleSidebar()
    }
}

struct MacRootView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Bindable var appState: MacAppState
    let appDelegate: MacAppDelegate
    @State private var dismissedWelcome = false
    @State private var shell = MacShellState()
    @AppStorage("mainWindow.sidebarExpanded") private var isSidebarExpanded = true

    var body: some View {
        ZStack(alignment: .topLeading) {
            MacPalette.canvas(scheme)
            RadialGradient(
                colors: [MacPalette.ambientWash(scheme), .clear],
                center: UnitPoint(x: 0.72, y: 0.06),
                startRadius: 20,
                endRadius: 460
            )

            HStack(spacing: 0) {
                MacSidebarCard(appState: appState, appDelegate: appDelegate, onToggle: toggleSidebar)
                    .padding(.leading, MacLayout.sidebarInset)
                    .padding(.vertical, MacLayout.sidebarInset)
                    .frame(
                        width: isSidebarExpanded ? MacLayout.sidebarWidth + MacLayout.sidebarInset : 0,
                        alignment: .trailing
                    )
                    .opacity(isSidebarExpanded ? 1 : 0)
                    .allowsHitTesting(isSidebarExpanded)
                    .accessibilityHidden(!isSidebarExpanded)
                detailContent
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            }
        }
        .ignoresSafeArea()
        .frame(
            minWidth: MacLayout.minWindowWidth,
            idealWidth: MacLayout.defaultWindowWidth,
            maxWidth: .infinity,
            minHeight: MacLayout.minWindowHeight,
            idealHeight: MacLayout.defaultWindowHeight,
            maxHeight: .infinity
        )
        .tint(MacPalette.brand(scheme))
        .environment(shell)
        .overlay(alignment: .top) { toastOverlay }
        .overlay(alignment: .bottomTrailing) { bannerOverlay }
        .animation(.easeInOut(duration: 0.2), value: appState.toast?.id)
        .animation(.easeInOut(duration: 0.2), value: appState.actionBanner?.id)
        .onAppear {
            shell.isSidebarExpanded = isSidebarExpanded
            shell.onToggleSidebar = toggleSidebar
            appDelegate.trafficLights.setSidebarExpanded(isSidebarExpanded, animated: false)
        }
        .onChange(of: reduceMotion) {
            shell.onToggleSidebar = toggleSidebar
        }
        .onReceive(NotificationCenter.default.publisher(for: .toggleMacSidebar)) { _ in
            toggleSidebar()
        }
    }

    private func toggleSidebar() {
        let next = !isSidebarExpanded
        appDelegate.trafficLights.setSidebarExpanded(next, animated: !reduceMotion)
        withAnimation(reduceMotion ? nil : MacMotion.sidebar) {
            isSidebarExpanded = next
            shell.isSidebarExpanded = next
        }
    }

    @ViewBuilder
    private var toastOverlay: some View {
        if let toast = appState.toast {
            TsubasaXFloatingToast(toast: toast) {
                appState.dismissToast()
            }
            .padding(.top, 14)
            .transition(.move(edge: .top).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var bannerOverlay: some View {
        if let banner = appState.actionBanner {
            TsubasaXActionBannerCard(
                style: banner.style,
                title: banner.title,
                detail: banner.detail,
                actionTitle: banner.actionTitle,
                action: {
                    Task { await appState.handleBannerAction() }
                },
                dismissAction: {
                    appState.actionBanner = nil
                }
            )
            .frame(maxWidth: 380)
            .padding(20)
            .transition(.move(edge: .bottom).combined(with: .opacity))
        }
    }

    @ViewBuilder
    private var detailContent: some View {
        let shouldShowWelcome = !dismissedWelcome
            && !appState.config.canStartCore
            && appState.config.subscriptions.isEmpty
            && appState.activeTab == .overview

        if shouldShowWelcome {
            WelcomeImportView(appState: appState) {
                dismissedWelcome = true
            }
        } else {
            switch appState.activeTab {
            case .overview:
                OverviewView(appState: appState, telemetry: appState.telemetryStore)
            case .policies:
                PoliciesView(appState: appState)
            case .machines:
                MacMachinesView(appState: appState)
            case .rules:
                RulesView(appState: appState)
            case .connections:
                ConnectionsView(appState: appState, store: appState.connectionsStore)
            case .logs:
                LogsView(appState: appState, store: appState.logStore)
            }
        }
    }
}

struct MacPageScaffold<Toolbar: View, Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(MacShellState.self) private var shell: MacShellState?
    private let title: String
    private let toolbar: Toolbar
    private let content: Content

    init(title: String, @ViewBuilder toolbar: () -> Toolbar, @ViewBuilder content: () -> Content) {
        self.title = title
        self.toolbar = toolbar()
        self.content = content()
    }

    var body: some View {
        let isExpanded = shell?.isSidebarExpanded ?? true
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 0) {
                    Color.clear
                        .frame(width: 66, height: 1)
                    MacGlassIconButton(systemImage: "sidebar.leading", help: "显示侧边栏", fontSize: 13) {
                        shell?.toggleSidebar()
                    }
                    Color.clear
                        .frame(width: 8, height: 1)
                }
                .frame(width: isExpanded ? 0 : 102, alignment: .trailing)
                .clipped()
                .opacity(isExpanded ? 0 : 1)
                .allowsHitTesting(!isExpanded)
                .accessibilityHidden(isExpanded)

                Text(title)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .allowsHitTesting(false)
                Spacer(minLength: 12)
                toolbar
            }
            .padding(.horizontal, MacLayout.pageHorizontalPadding)
            .frame(height: MacLayout.headerHeight)
            .background(WindowDragRegion())

            content
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
    }
}
