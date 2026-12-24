import OroDesignSystem
import OroShared
import SwiftUI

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
    @State private var activeSheet: ActiveSheet?
    @State private var showCircuitResetConfirmation = false

    var body: some View {
        NavigationStack {
            ZStack(alignment: .top) {
                OroPalette.canvasBackground(for: colorScheme)
                    .ignoresSafeArea()

                LinearGradient(
                    colors: [
                        OroPalette.ambientTint(
                            state: appState.lifecycleState,
                            isTCPFallback: appState.telemetry.isTCPFallbackActive,
                            colorScheme: colorScheme
                        ),
                        .clear,
                    ],
                    startPoint: .top,
                    endPoint: .center
                )
                .ignoresSafeArea()
                .allowsHitTesting(false)

                ScrollView {
                    VStack(spacing: 14) {
                        HomePriorityBannerSlot(
                            onOpenDiagnostics: { activeSheet = .diagnosticExport },
                            onRequestResetCircuit: { showCircuitResetConfirmation = true }
                        )

                        if appState.config.hasActiveNodes || appState.isTunnelActive || appState.isTransitioning {
                            activeDashboard
                        } else {
                            HomeEmptyImportDeck(
                                onScanQR: { activeSheet = .qrScanner },
                                onAddSubscription: { activeSheet = .addSubscription },
                                onImportURI: { activeSheet = .importURI },
                                onAddManual: { activeSheet = .addManualNode }
                            )
                        }
                    }
                    .padding(.horizontal, OroSpacing.lg)
                    .padding(.top, OroSpacing.sm)
                    .padding(.bottom, OroSpacing.xxl)
                    .oroReadableWidth(OroLayout.compactReadableMaxWidth)
                }
            }
            .navigationTitle("Oro Proxy")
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

    private var activeDashboard: some View {
        let isDirectPath = appState.config.settings.outboundMode == .direct
            || resolvedHopTag == OroConstants.outboundDirect
        let displaySamples = appState.isTunnelActive ? appState.telemetry.trafficSamples : []
        let displayDownload = appState.isTunnelActive
            ? UInt64(max(0, appState.telemetry.coreStatus.downloadTotal))
            : 0
        let displayUpload = appState.isTunnelActive
            ? UInt64(max(0, appState.telemetry.coreStatus.uploadTotal))
            : 0
        let displayConnections = appState.isTunnelActive
            ? appState.telemetry.coreStatus.activeConnections
            : 0
        let displayTelemetry = (appState.isTunnelActive && !isDirectPath)
            ? appState.telemetry.coreStatus.primaryTsubasaTelemetry
            : nil
        let displayMemory = appState.isTunnelActive
            ? appState.telemetry.coreStatus.memory
            : MemoryStatsSnapshot()

        return VStack(spacing: 14) {
            OroTunnelStatusBar(
                state: appState.lifecycleState,
                isTCPFallback: appState.telemetry.isTCPFallbackActive,
                connectedSince: appState.connectedSince,
                activeNodeCount: appState.config.activeNodes.count,
                isTransitioning: appState.isTransitioning
            ) {
                Task { await appState.toggleConnection() }
            }

            OroActivityPulseCard(
                samples: displaySamples,
                downloadTotal: displayDownload,
                uploadTotal: displayUpload,
                activeConnections: displayConnections
            ) {
                appState.observabilitySegment = .connections
                appState.selectedTab = .observability
            }

            OroRouteTopologyCard(
                isActive: appState.isTunnelActive,
                outboundMode: appState.config.settings.outboundMode,
                outboundLabel: appState.config.settings.outboundMode == .direct
                    ? "直连"
                    : OutboundDisplayName.displayName(for: appState.selectedDefaultMember),
                resolvedNodeName: isDirectPath ? "直连" : OutboundDisplayName.displayName(for: resolvedHopTag),
                telemetry: displayTelemetry,
                memoryStats: displayMemory,
                enableIPv6: appState.config.settings.dns.enableIPv6,
                onSelectMode: { mode in
                    Task { await appState.setOutboundMode(mode) }
                },
                onOpenOutboundPicker: { activeSheet = .outboundPicker },
                onSpeedTest: {
                    Task { await appState.testGroupDelay(groupTag: OroConstants.groupDefault) }
                }
            )
        }
    }

    private var resolvedHopTag: String {
        if appState.isTunnelActive, !appState.telemetry.resolvedDefaultNode.isEmpty {
            return appState.telemetry.resolvedDefaultNode
        }
        return appState.selectedDefaultMember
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
            OroTunnelStatusBar(
                state: .disconnected,
                isTCPFallback: false,
                connectedSince: nil,
                activeNodeCount: 0,
                isTransitioning: false,
                onToggle: {}
            )

            OroSurfaceCard(padding: 0) {
                VStack(spacing: 0) {
                    importRow(
                        title: "扫描二维码",
                        symbol: "qrcode.viewfinder",
                        tint: OroPalette.badgeBlue(for: colorScheme),
                        action: onScanQR
                    )
                    Divider().padding(.leading, 54)
                    importRow(
                        title: "添加订阅链接",
                        symbol: "icloud.and.arrow.down.fill",
                        tint: OroPalette.badgeGold(for: colorScheme),
                        action: onAddSubscription
                    )
                    Divider().padding(.leading, 54)
                    importRow(
                        title: "粘贴节点链接",
                        symbol: "link",
                        tint: OroPalette.badgeGreen(for: colorScheme),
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

            OroSurfaceCard(padding: 12) {
                HStack {
                    OroIconBadge("doc.on.clipboard.fill", tint: OroPalette.badgeGold(for: colorScheme))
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
                        .tint(OroPalette.prominentBrandFill(for: colorScheme))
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
                OroIconBadge(symbol, tint: tint)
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
        .buttonStyle(.plain)
    }

    private func handleClipboardImport(_ raw: String) async {
        isImporting = true
        defer { isImporting = false }
        do {
            let summary = try await appState.importSmartPayload(raw)
            appState.bannerMessage = summary
            appState.presentPendingVPNAuthorizationIfNeeded()
        } catch {
            appState.lastErrorMessage = error.localizedDescription
        }
    }
}
