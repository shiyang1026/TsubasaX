import OroDesignSystem
import OroShared
import SwiftUI

struct RootTabView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        @Bindable var state = appState

        Group {
            #if compiler(>=6.2)
            if #available(iOS 26, *) {
                modernLiquidGlassTabView(selection: $state.selectedTab)
            } else {
                legacyTabView(selection: $state.selectedTab)
            }
            #else
            legacyTabView(selection: $state.selectedTab)
            #endif
        }
        .tint(OroPalette.accent(for: colorScheme))
        .onChange(of: appState.selectedTab) { _, newTab in
            if newTab == .observability {
                Task { await appState.refreshObservabilityNow() }
            }
        }
        .sheet(isPresented: $state.showOnboarding) {
            OnboardingSheetView()
                .environment(appState)
        }
        .confirmationDialog(
            appState.pendingExternalImport?.title ?? "确认导入",
            isPresented: pendingImportBinding,
            titleVisibility: .visible,
            presenting: appState.pendingExternalImport
        ) { _ in
            Button("确认导入") {
                Task { await appState.confirmPendingExternalImport() }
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

    #if compiler(>=6.2)
    @available(iOS 26, *)
    private func modernLiquidGlassTabView(selection: Binding<RootTab>) -> some View {
        TabView(selection: selection) {
            Tab("首页", systemImage: "house", value: RootTab.home) {
                HomeTabView()
            }
            Tab("节点", systemImage: "server.rack", value: RootTab.nodes) {
                NodesTabView()
            }
            Tab("观测", systemImage: "waveform.path.ecg", value: RootTab.observability) {
                ObservabilityTabView()
            }
            Tab("设置", systemImage: "gearshape", value: RootTab.settings) {
                SettingsTabView()
            }
        }
        .tabBarMinimizeBehavior(.onScrollDown)
        .tabViewBottomAccessory {
            TunnelBottomAccessoryBar()
        }
    }
    #endif

    private func legacyTabView(selection: Binding<RootTab>) -> some View {
        TabView(selection: selection) {
            HomeTabView()
                .tabItem { Label("首页", systemImage: "house") }
                .tag(RootTab.home)
            NodesTabView()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    LegacyBottomAccessoryContainer()
                }
                .tabItem { Label("节点", systemImage: "server.rack") }
                .tag(RootTab.nodes)
            ObservabilityTabView()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    LegacyBottomAccessoryContainer()
                }
                .tabItem { Label("观测", systemImage: "waveform.path.ecg") }
                .tag(RootTab.observability)
            SettingsTabView()
                .safeAreaInset(edge: .bottom, spacing: 0) {
                    LegacyBottomAccessoryContainer()
                }
                .tabItem { Label("设置", systemImage: "gearshape") }
                .tag(RootTab.settings)
        }
    }
}

#if compiler(>=6.2)
@available(iOS 26, *)
private struct TunnelBottomAccessoryBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.tabViewBottomAccessoryPlacement) private var placement
    @State private var toggleTapCounter = 0

    var body: some View {
        let statusColor = OroPalette.statusColor(for: appState.lifecycleState, colorScheme: colorScheme)
        HStack(spacing: 10) {
            Button {
                appState.selectedTab = .home
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(appState.lifecycleState.displayTitle(isTCPFallback: appState.isTCPFallbackActive))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if placement != .inline {
                            Text(accessorySubtitle)
                                .font(.caption2.monospacedDigit())
                                .foregroundStyle(.secondary)
                                .contentTransition(.numericText())
                                .lineLimit(1)
                        }
                    }
                    Spacer(minLength: 8)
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
                .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(Circle())
            .disabled(appState.isTransitioning)
            .sensoryFeedback(.impact(weight: .medium), trigger: toggleTapCounter)
            .accessibilityLabel(appState.isTunnelActive ? "断开代理" : "连接代理")
        }
        .padding(.horizontal, 14)
    }

    private var accessorySubtitle: String {
        if appState.isTunnelActive, let latest = appState.trafficSamples.last {
            let down = ByteRateFormatter.formatRate(latest.downloadBytesPerSec)
            return "\(appState.currentSelectedDefaultOutbound) · ↓\(down)"
        }
        return appState.currentSelectedDefaultOutbound
    }
}
#endif

private struct LegacyBottomAccessoryContainer: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let visible = appState.selectedTab != .home && (appState.isTunnelActive || appState.isTransitioning)
        Group {
            if visible {
                LegacyBottomAccessoryBar()
                    .padding(.horizontal, 16)
                    .padding(.bottom, 6)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(reduceMotion ? nil : .spring(response: 0.32, dampingFraction: 0.84), value: visible)
    }
}

private struct LegacyBottomAccessoryBar: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var toggleTapCounter = 0

    var body: some View {
        let statusColor = OroPalette.statusColor(for: appState.lifecycleState, colorScheme: colorScheme)
        HStack(spacing: 10) {
            Button {
                appState.selectedTab = .home
            } label: {
                HStack(spacing: 10) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(appState.lifecycleState.displayTitle(isTCPFallback: appState.isTCPFallbackActive))
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Text(subtitleText)
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .contentTransition(.numericText())
                            .lineLimit(1)
                    }
                    Spacer(minLength: 8)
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
                .frame(width: 28, height: 28)
            }
            .buttonStyle(.borderedProminent)
            .clipShape(Circle())
            .disabled(appState.isTransitioning)
            .sensoryFeedback(.impact(weight: .medium), trigger: toggleTapCounter)
            .accessibilityLabel(appState.isTunnelActive ? "断开代理" : "连接代理")
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.regularMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(.quaternary, lineWidth: 0.5))
        .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.10), radius: 10, y: 4)
    }

    private var subtitleText: String {
        if appState.isTunnelActive, let latest = appState.trafficSamples.last {
            let down = ByteRateFormatter.formatRate(latest.downloadBytesPerSec)
            return "\(appState.currentSelectedDefaultOutbound) · ↓\(down)"
        }
        return appState.currentSelectedDefaultOutbound
    }
}
