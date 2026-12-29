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
                    VStack(spacing: TsubasaXSpacing.lg) {
                        if hasConfiguredDashboard {
                            HomeHeroControlCard(
                                onOpenOutboundPicker: { activeSheet = .outboundPicker }
                            )
                        }

                        HomePriorityBannerSlot(
                            onOpenDiagnostics: { activeSheet = .diagnosticExport },
                            onRequestResetCircuit: { showCircuitResetConfirmation = true }
                        )

                        if hasConfiguredDashboard {
                            HomeDashboardBodySection()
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
                    .padding(.top, TsubasaXSpacing.sm)
                    .padding(.bottom, 40)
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

struct HomePriorityBannerSlot: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var circuitCountdownActive = false
    let onOpenDiagnostics: @MainActor () -> Void
    let onRequestResetCircuit: @MainActor () -> Void

    var body: some View {
        let currentBanner = appState.activeHomeBanner()
        Group {
            if circuitCountdownActive {
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    if let banner = appState.activeHomeBanner(at: context.date) {
                        bannerStrip(for: banner)
                    }
                }
            } else if let currentBanner {
                bannerStrip(for: currentBanner)
            }
        }
        .animation(
            reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.28, bounce: 0.06),
            value: currentBanner != nil
        )
        .task(id: appState.crashHistory.circuitTrippedUntil) {
            guard let until = appState.crashHistory.circuitTrippedUntil else {
                circuitCountdownActive = false
                return
            }
            let remaining = until.timeIntervalSinceNow
            guard remaining > 0 else {
                circuitCountdownActive = false
                return
            }
            circuitCountdownActive = true
            try? await Task.sleep(for: .seconds(remaining + 0.25))
            if !Task.isCancelled {
                circuitCountdownActive = false
            }
        }
    }

    @ViewBuilder
    private func bannerStrip(for banner: HomeBannerKind) -> some View {
        switch banner {
        case let .circuitBreakerTripped(remaining, _):
            TsubasaXActionBannerCard(
                style: .error,
                symbol: "bolt.slash.fill",
                title: "已暂停自动重连",
                detail: "冷却剩余 \(remaining)s",
                actionTitle: "重置",
                action: onRequestResetCircuit
            )
        case .crashDetected:
            TsubasaXActionBannerCard(
                style: .warning,
                symbol: "exclamationmark.triangle.fill",
                title: "上次连接异常中断",
                actionTitle: "诊断",
                action: onOpenDiagnostics,
                dismissAction: { appState.dismissAndResetCrashWarning() }
            )
        case .vpnPermissionDenied:
            TsubasaXActionBannerCard(
                style: .warning,
                symbol: "lock.shield.fill",
                title: "未授予系统 VPN 权限",
                actionTitle: "授权",
                action: { Task { await appState.connect() } }
            )
        case let .lastError(message):
            TsubasaXActionBannerCard(
                style: .error,
                symbol: "xmark.octagon.fill",
                title: "操作未完成",
                detail: message,
                actionTitle: "日志",
                action: {
                    appState.observabilitySegment = .logs
                    appState.selectedTab = .observability
                },
                dismissAction: { appState.lastErrorMessage = nil }
            )
        case .pendingConfigChanges:
            TsubasaXActionBannerCard(
                style: .info,
                symbol: "arrow.clockwise",
                title: "配置已更新",
                detail: "重连后生效",
                actionTitle: "重连",
                action: { Task { await appState.reconnectToApplyChanges() } }
            )
        case .ipcStale:
            TsubasaXActionBannerCard(
                style: .warning,
                symbol: "wifi.exclamationmark",
                title: "状态同步超时",
                actionTitle: "重连",
                action: { Task { await appState.reconnectToApplyChanges() } }
            )
        }
    }
}

// Isolated Observation subviews below ensure 1.5s traffic polling only invalidates the activity
// and topology cards while keeping hero controls and scroll chrome idle.
private struct HomeDashboardBodySection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let transition: AnyTransition = reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98))
        Group {
            if appState.isTunnelActive {
                VStack(spacing: TsubasaXSpacing.lg) {
                    HomeActivitySection()
                    HomeTopologySection()
                }
                .transition(transition)
            } else if let summary = appState.telemetry.lastSessionSummary {
                TsubasaXLastSessionCard(summary: summary, relativeReference: appState.lastForegroundDate)
                    .opacity(appState.isTransitioning ? 0.62 : 1.0)
                    .transition(transition)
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
            memoryStats: appState.telemetry.coreStatus.memory,
            initiallyExpanded: true
        ) {
            Task { await appState.testGroupDelay(groupTag: TsubasaXConstants.groupDefault) }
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
        let brand = TsubasaXPalette.brand(for: colorScheme)

        VStack(spacing: TsubasaXSpacing.lg) {
            TsubasaXHeroHeaderCard(
                symbol: "shield.lefthalf.filled",
                symbolTint: brand,
                symbolStyle: .gradient,
                title: "开始配置网络",
                subtitle: "导入订阅或节点后即可一键开启加密隧道",
                statusTitle: "未配置",
                statusSymbol: "sparkles",
                statusTint: brand
            ) {
                HStack(spacing: TsubasaXSpacing.sm) {
                    TsubasaXHeroActionButton(
                        "扫描二维码",
                        symbol: "qrcode.viewfinder",
                        prominence: .prominent,
                        tint: TsubasaXPalette.prominentBrandFill(for: colorScheme),
                        action: onScanQR
                    )
                    TsubasaXHeroActionButton(
                        "添加订阅",
                        symbol: "icloud.and.arrow.down.fill",
                        prominence: .regular,
                        tint: brand,
                        action: onAddSubscription
                    )
                }
            }

            TsubasaXStepGuideCard(
                title: "三步完成接入",
                accent: brand,
                steps: [
                    TsubasaXGuideStep(number: 1, title: "导入配置", detail: "扫码、订阅链接或剪贴板快速导入"),
                    TsubasaXGuideStep(number: 2, title: "选择出站策略", detail: "支持规则分流、全局代理与直连切换"),
                    TsubasaXGuideStep(number: 3, title: "一键启动隧道", detail: "系统级加密转发并实时查看链路质量"),
                ]
            )

            TsubasaXSurfaceCard(padding: 0) {
                VStack(spacing: 0) {
                    importRow(
                        title: "粘贴节点链接",
                        symbol: "link",
                        tint: TsubasaXPalette.badgeGreen(for: colorScheme),
                        action: onImportURI
                    )
                    Divider().padding(.leading, 56)
                    importRow(
                        title: "手动填写节点",
                        symbol: "slider.horizontal.3",
                        tint: .indigo,
                        action: onAddManual
                    )
                }
            }

            TsubasaXSurfaceCard(padding: 14) {
                HStack(spacing: 12) {
                    TsubasaXIconBadge("doc.on.clipboard.fill", tint: TsubasaXPalette.badgeBlue(for: colorScheme))
                    Text("剪贴板智能导入")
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
                    .accessibilityHidden(true)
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

struct HomeHeroTransitionArcRing: View {
    let color: Color
    let colorScheme: ColorScheme
    let reduceMotion: Bool
    @State private var spinning = false

    var body: some View {
        ZStack {
            Circle()
                .strokeBorder(color.opacity(colorScheme == .dark ? 0.20 : 0.16), lineWidth: 2.5)
                .frame(width: 64, height: 64)
            if !reduceMotion {
                Circle()
                    .trim(from: 0.0, to: 0.34)
                    .stroke(
                        AngularGradient(
                            gradient: Gradient(colors: [color.opacity(0.08), color]),
                            center: .center,
                            startAngle: .degrees(0),
                            endAngle: .degrees(120)
                        ),
                        style: StrokeStyle(lineWidth: 2.8, lineCap: .round)
                    )
                    .frame(width: 61, height: 61)
                    .rotationEffect(.degrees(spinning ? 360 : 0))
                    .onAppear {
                        withAnimation(.linear(duration: 0.9).repeatForever(autoreverses: false)) {
                            spinning = true
                        }
                    }
                    .onDisappear { spinning = false }
            }
        }
        .accessibilityHidden(true)
    }
}
