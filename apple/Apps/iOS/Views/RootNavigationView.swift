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
            .navigationTitle("Oro Proxy")
            .navigationSplitViewColumnWidth(min: 220, ideal: 250)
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
        if #available(iOS 18, *) {
            modernTabView
        } else {
            legacyTabView
        }
    }

    @available(iOS 18, *)
    private var modernTabView: some View {
        TabView(selection: $selection) {
            Tab(RootTab.home.title, systemImage: RootTab.home.symbolName, value: RootTab.home) {
                HomeView()
            }
            Tab(RootTab.nodes.title, systemImage: RootTab.nodes.symbolName, value: RootTab.nodes) {
                NodesView()
            }
            Tab(
                RootTab.observability.title,
                systemImage: RootTab.observability.symbolName,
                value: RootTab.observability
            ) {
                ObservabilityView()
            }
            Tab(RootTab.settings.title, systemImage: RootTab.settings.symbolName, value: RootTab.settings) {
                SettingsView()
            }
        }
        .oroTabBarMinimizeOnScroll()
    }

    private var legacyTabView: some View {
        TabView(selection: $selection) {
            HomeView()
                .tabItem { Label(RootTab.home.title, systemImage: RootTab.home.symbolName) }
                .tag(RootTab.home)
            NodesView()
                .tabItem { Label(RootTab.nodes.title, systemImage: RootTab.nodes.symbolName) }
                .tag(RootTab.nodes)
            ObservabilityView()
                .tabItem {
                    Label(RootTab.observability.title, systemImage: RootTab.observability.symbolName)
                }
                .tag(RootTab.observability)
            SettingsView()
                .tabItem { Label(RootTab.settings.title, systemImage: RootTab.settings.symbolName) }
                .tag(RootTab.settings)
        }
    }
}
