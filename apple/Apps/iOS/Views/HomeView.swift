import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct HomeView: View {
    enum ActiveSheet: Identifiable {
        case outboundPicker
        case diagnosticExport
        case addSubscription
        case importURI
        case addManualNode
        case qrScanner

        var id: String {
            switch self {
            case .outboundPicker: "outboundPicker"
            case .diagnosticExport: "diagnosticExport"
            case .addSubscription: "addSubscription"
            case .importURI: "importURI"
            case .addManualNode: "addManualNode"
            case .qrScanner: "qrScanner"
            }
        }
    }

    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.horizontalSizeClass) private var horizontalSizeClass
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var activeSheet: ActiveSheet?
    @State private var showCircuitResetConfirmation = false

    private struct AmbientVisualKey: Equatable {
        let state: ConnectionLifecycleState
        let isTCPFallback: Bool
    }

    private var hasConfiguredDashboard: Bool {
        appState.config.canStartCore || appState.isTunnelActive || appState.isTransitioning
    }

    private var ambientKey: AmbientVisualKey {
        AmbientVisualKey(
            state: appState.lifecycleState,
            isTCPFallback: appState.effectiveIsTCPFallbackActive
        )
    }

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                TsubasaXPalette.canvasBackground(for: colorScheme)
                    .ignoresSafeArea()

                RadialGradient(
                    colors: TsubasaXPalette.ambientGradientColors(
                        state: appState.lifecycleState,
                        isTCPFallback: appState.effectiveIsTCPFallbackActive,
                        colorScheme: colorScheme
                    ),
                    center: UnitPoint(x: 0.5, y: -0.05),
                    startRadius: 20,
                    endRadius: colorScheme == .dark ? 420 : 360
                )
                .frame(height: colorScheme == .dark ? 440 : 360)
                .ignoresSafeArea(edges: .top)
                .allowsHitTesting(false)
                .animation(
                    reduceMotion ? .easeInOut(duration: 0.2) : .easeInOut(duration: 0.45),
                    value: ambientKey
                )

                ScrollView {
                    VStack(spacing: 14) {
                        if hasConfiguredDashboard {
                            HomeTopBarSection(
                                onOpenOutboundPicker: { activeSheet = .outboundPicker }
                            )
                        }

                        HomePriorityBannerSlot(
                            onOpenDiagnostics: { activeSheet = .diagnosticExport },
                            onRequestResetCircuit: { showCircuitResetConfirmation = true }
                        )

                        if hasConfiguredDashboard {
                            HomeControlBarSection()
                            HomeDashboardBodySection(
                                onOpenOutboundPicker: { activeSheet = .outboundPicker }
                            )
                        } else {
                            HomeEmptyImportDeck(
                                onScanQR: { activeSheet = .qrScanner },
                                onAddSubscription: { activeSheet = .addSubscription },
                                onImportURI: { activeSheet = .importURI },
                                onAddManual: { activeSheet = .addManualNode }
                            )
                        }
                    }
                    .padding(.horizontal, TsubasaXSpacing.lg)
                    .padding(.top, TsubasaXSpacing.xs)
                    .padding(.bottom, TsubasaXSpacing.xxl)
                    .tsubasaxReadableWidth(TsubasaXLayout.compactReadableMaxWidth)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar(horizontalSizeClass == .regular ? .visible : .hidden, for: .navigationBar)
            .sheet(
                item: $activeSheet,
                onDismiss: { appState.presentPendingVPNAuthorizationIfNeeded() },
                content: { sheet in
                    sheetContent(for: sheet)
                }
            )
            .confirmationDialog(
                "重置熔断保护？",
                isPresented: $showCircuitResetConfirmation,
                titleVisibility: .visible
            ) {
                Button("立即重置", role: .destructive) {
                    appState.dismissAndResetCrashWarning()
                }
                Button("取消", role: .cancel) {}
            }
        }
    }

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .outboundPicker:
            QuickOutboundPickerSheet()
                .environment(appState)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .diagnosticExport:
            DiagnosticExportSheet()
                .environment(appState)
                .presentationDetents([.medium, .large])
                .presentationDragIndicator(.visible)
        case .addSubscription:
            AddSubscriptionSheet().environment(appState)
        case .importURI:
            ImportURISheet().environment(appState)
        case .addManualNode:
            AddManualNodeSheet().environment(appState)
        case .qrScanner:
            QRScannerSheet { payload in
                Task {
                    await appState.importScannedPayload(payload)
                    appState.presentPendingVPNAuthorizationIfNeeded()
                }
            }
        }
    }
}

// Isolated Observation subviews below ensure 1.5s traffic polling only invalidates the activity
// and topology cards while keeping top bar, control bar, and scroll chrome idle.
private struct HomeTopBarSection: View {
    @Environment(AppState.self) private var appState
    let onOpenOutboundPicker: @MainActor () -> Void

    var body: some View {
        let hasNodes = appState.config.hasActiveNodes || appState.isTunnelActive
        let isMeshOnly = appState.config.isMeshOnlyMode
        let title: String = if isMeshOnly {
            "仅组网（直连上网）"
        } else if !hasNodes {
            "未配置"
        } else if appState.isDirectPath {
            "直连"
        } else {
            OutboundDisplayName.displayName(for: appState.currentSelectedDefaultOutbound)
        }
        let rtt: Int? = (appState.isTunnelActive && !appState.isDirectPath && !isMeshOnly)
            ? appState.telemetry.displayedRTTMS
            : nil

        TsubasaXHomeTopBar(
            state: appState.lifecycleState,
            isTCPFallback: appState.effectiveIsTCPFallbackActive,
            outboundTitle: title,
            rttMS: rtt,
            outboundMode: appState.config.settings.outboundMode,
            canPickOutbound: appState.config.hasActiveNodes || !appState.config.activeMeshExits.isEmpty,
            showModeControl: appState.config.hasActiveNodes || !appState.config.activeMeshExits.isEmpty,
            onOpenOutboundPicker: onOpenOutboundPicker,
            onSelectMode: { mode in
                Task { await appState.setOutboundMode(mode) }
            }
        )
    }
}

private struct HomeControlBarSection: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let isDirectPath = appState.isDirectPath
        let indicator: TsubasaXChannelIndicator? = (appState.isTunnelActive && !isDirectPath)
            ? appState.telemetry.channelIndicator
            : nil
        let elevatedLoss = appState.isTunnelActive
            && !isDirectPath
            && appState.telemetry.hasElevatedLoss

        TsubasaXTunnelStatusBar(
            state: appState.lifecycleState,
            isTCPFallback: appState.effectiveIsTCPFallbackActive,
            connectedSince: appState.connectedSince,
            activeNodeCount: appState.config.activeNodes.count,
            isTransitioning: appState.isTransitioning,
            channelIndicator: indicator,
            enableIPv6: appState.config.settings.dns.enableIPv6,
            hasElevatedLoss: elevatedLoss,
            isMeshOnlyMode: appState.config.isMeshOnlyMode
        ) {
            Task { await appState.toggleConnection() }
        }
    }
}

private struct HomeDashboardBodySection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let onOpenOutboundPicker: @MainActor () -> Void

    private var contentTransition: AnyTransition {
        if reduceMotion {
            return .opacity
        }
        return .opacity.combined(with: .scale(scale: 0.98))
    }

    var body: some View {
        Group {
            if appState.isTunnelActive {
                VStack(spacing: 14) {
                    HomeActivitySection()
                    HomeTopologySection()
                }
                .transition(contentTransition)
            } else {
                HomeStoppedSection(onOpenOutboundPicker: onOpenOutboundPicker)
                    .opacity(appState.isTransitioning ? 0.62 : 1.0)
                    .transition(contentTransition)
            }
        }
        .animation(
            reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.34, bounce: 0.06),
            value: appState.isTunnelActive
        )
    }
}

private struct HomeActivitySection: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        TsubasaXActivityPulseCard(
            samples: appState.telemetry.trafficSamples,
            downloadTotal: UInt64(max(0, appState.telemetry.coreStatus.downloadTotal)),
            uploadTotal: UInt64(max(0, appState.telemetry.coreStatus.uploadTotal)),
            activeConnections: appState.telemetry.coreStatus.activeConnections
        ) {
            appState.observabilitySegment = .connections
            appState.selectedTab = .observability
        }
    }
}

private struct HomeTopologySection: View {
    @Environment(AppState.self) private var appState

    var body: some View {
        let isDirectPath = appState.isDirectPath
        let displayTelemetry = isDirectPath ? nil : appState.telemetry.coreStatus.primaryTsubasaTelemetry

        TsubasaXRouteTopologyCard(
            isActive: appState.isTunnelActive,
            outboundMode: appState.config.settings.outboundMode,
            outboundLabel: appState.config.settings.outboundMode == .direct
                ? "直连"
                : OutboundDisplayName.displayName(for: appState.selectedDefaultMember),
            resolvedNodeName: isDirectPath
                ? "直连"
                : OutboundDisplayName.displayName(for: appState.currentSelectedDefaultOutbound),
            telemetry: displayTelemetry,
            linkHealth: isDirectPath ? .healthy : appState.telemetry.linkHealth,
            memoryStats: appState.telemetry.coreStatus.memory
        ) {
            Task { await appState.testGroupDelay(groupTag: TsubasaXConstants.groupDefault) }
        }
    }
}

private struct HomeStoppedSection: View {
    @Environment(AppState.self) private var appState
    let onOpenOutboundPicker: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 14) {
            if let summary = appState.telemetry.lastSessionSummary {
                TsubasaXLastSessionCard(summary: summary, relativeReference: appState.lastForegroundDate)
            }

            TsubasaXDefaultOutboundRowCard(
                outboundLabel: appState.config.settings.outboundMode == .direct
                    ? "直连"
                    : OutboundDisplayName.displayName(for: appState.selectedDefaultMember),
                activeNodeCount: appState.config.activeNodes.count,
                onTap: onOpenOutboundPicker
            )
        }
    }
}

private struct HomeEmptyImportDeck: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var isImporting = false

    let onScanQR: @MainActor () -> Void
    let onAddSubscription: @MainActor () -> Void
    let onImportURI: @MainActor () -> Void
    let onAddManual: @MainActor () -> Void

    var body: some View {
        VStack(spacing: 14) {
            TsubasaXTunnelStatusBar(
                state: .disconnected,
                isTCPFallback: false,
                connectedSince: nil,
                activeNodeCount: 0,
                isTransitioning: false,
                onToggle: {}
            )

            TsubasaXSurfaceCard(padding: 0) {
                VStack(spacing: 0) {
                    importRow(
                        title: "扫描二维码",
                        symbol: "qrcode.viewfinder",
                        tint: TsubasaXPalette.badgeBlue(for: colorScheme),
                        action: onScanQR
                    )
                    Divider().padding(.leading, 54)
                    importRow(
                        title: "添加订阅链接",
                        symbol: "icloud.and.arrow.down.fill",
                        tint: TsubasaXPalette.prominentBrandFill(for: colorScheme),
                        action: onAddSubscription
                    )
                    Divider().padding(.leading, 54)
                    importRow(
                        title: "粘贴节点链接",
                        symbol: "link",
                        tint: TsubasaXPalette.badgeGreen(for: colorScheme),
                        action: onImportURI
                    )
                    Divider().padding(.leading, 54)
                    importRow(
                        title: "手动填写节点",
                        symbol: "slider.horizontal.3",
                        tint: .indigo,
                        action: onAddManual
                    )
                }
            }

            TsubasaXSurfaceCard(padding: 12) {
                HStack {
                    TsubasaXIconBadge("doc.on.clipboard.fill", tint: TsubasaXPalette.badgeBlue(for: colorScheme))
                    Text("剪贴板导入")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if isImporting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        PasteButton(payloadType: String.self) { items in
                            guard let raw = items.first else { return }
                            Task { await handleClipboardImport(raw) }
                        }
                        .labelStyle(.titleOnly)
                        .buttonBorderShape(.capsule)
                        .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
                    }
                }
            }
        }
    }

    private func importRow(
        title: String,
        symbol: String,
        tint: Color,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 12) {
                TsubasaXIconBadge(symbol, tint: tint)
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)
            .contentShape(Rectangle())
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
    }

    private func handleClipboardImport(_ raw: String) async {
        isImporting = true
        defer { isImporting = false }
        do {
            let summary = try await appState.importSmartPayload(raw)
            appState.showToast(summary, style: .success)
            appState.presentPendingVPNAuthorizationIfNeeded()
        } catch {
            appState.lastErrorMessage = error.localizedDescription
        }
    }
}
