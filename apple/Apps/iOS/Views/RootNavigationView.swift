import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct RootNavigationView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        @Bindable var state = appState

        Group {
            if horizontalSizeClass == .regular {
                RegularSplitNavigationView(selection: $state.selectedTab)
            } else {
                CompactTabNavigationView(selection: $state.selectedTab)
            }
        }
        .tint(TsubasaXPalette.brand(for: colorScheme))
        .sensoryFeedback(trigger: appState.lastHapticEvent) { _, newValue in
            guard let outcome = newValue?.outcome else { return nil }
            switch outcome {
            case .connected:
                return .success
            case .disconnected:
                return .impact(flexibility: .soft, intensity: 0.50)
            case .failed:
                return .error
            }
        }
        .overlay(alignment: .top) {
            ZStack {
                if let toast = appState.activeToast {
                    TsubasaXFloatingToast(toast: toast) {
                        appState.dismissToast(id: toast.id)
                    }
                    .id(toast.id)
                    .padding(.top, horizontalSizeClass == .regular ? 16 : 52)
                    .padding(.horizontal, TsubasaXSpacing.lg)
                    .transition(toastTransition)
                }
            }
            .animation(
                reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.32, bounce: 0.12),
                value: appState.activeToast?.id
            )
            .zIndex(10)
        }
        .task(id: appState.activeToast?.id) {
            guard let toast = appState.activeToast else { return }
            AccessibilityNotification.Announcement(toast.message).post()
            try? await Task.sleep(for: .milliseconds(2600))
            if !Task.isCancelled {
                appState.dismissToast(id: toast.id)
            }
        }
        .onChange(of: appState.selectedTab) { _, newTab in
            appState.handleSelectedTabChange(to: newTab)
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
        .confirmationDialog(
            "目标节点暂不可达，已保持当前连接",
            isPresented: pendingForceSwitchBinding,
            titleVisibility: .visible,
            presenting: appState.pendingForceSwitch
        ) { pending in
            Button("强制切换") {
                Task { await appState.confirmForceSwitch(pending) }
            }
            Button("保持当前", role: .cancel) {
                appState.pendingForceSwitch = nil
            }
        } message: { pending in
            Text(
                pending.reason.isEmpty
                    ? "目标「\(pending.target)」预检未通过，是否仍强制切换？"
                    : "目标「\(pending.target)」暂不可达（\(pending.reason)），是否仍强制切换？"
            )
        }
    }

    private var toastTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .asymmetric(
            insertion: .scale(scale: 0.94).combined(with: .offset(y: -12)).combined(with: .opacity),
            removal: .scale(scale: 0.96).combined(with: .offset(y: -8)).combined(with: .opacity)
        )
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

    private var pendingForceSwitchBinding: Binding<Bool> {
        Binding(
            get: { appState.pendingForceSwitch != nil },
            set: { presented in
                if !presented {
                    appState.pendingForceSwitch = nil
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
            .listStyle(.sidebar)
            .navigationTitle("TsubasaX")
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
        case .machines:
            MachinesView()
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
            Tab(RootTab.machines.title, systemImage: RootTab.machines.symbolName, value: RootTab.machines) {
                MachinesView()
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
        .tsubasaxTabBarMinimizeOnScroll()
    }

    private var legacyTabView: some View {
        TabView(selection: $selection) {
            HomeView()
                .tabItem { Label(RootTab.home.title, systemImage: RootTab.home.symbolName) }
                .tag(RootTab.home)
            NodesView()
                .tabItem { Label(RootTab.nodes.title, systemImage: RootTab.nodes.symbolName) }
                .tag(RootTab.nodes)
            MachinesView()
                .tabItem { Label(RootTab.machines.title, systemImage: RootTab.machines.symbolName) }
                .tag(RootTab.machines)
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
