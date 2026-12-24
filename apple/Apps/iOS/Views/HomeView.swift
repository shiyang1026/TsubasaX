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
    @State private var activeSheet: ActiveSheet?
    @State private var showCircuitResetConfirmation = false

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: OroSpacing.lg) {
                    HomePriorityBannerSlot(
                        onOpenDiagnostics: { activeSheet = .diagnosticExport },
                        onRequestResetCircuit: { showCircuitResetConfirmation = true }
                    )

                    if appState.config.hasActiveNodes {
                        HomeConnectionControlBody(
                            onOpenOutboundPicker: { activeSheet = .outboundPicker }
                        )
                    } else {
                        HomeOnboardingCanvas(
                            onScanQR: { activeSheet = .qrScanner },
                            onAddSubscription: { activeSheet = .addSubscription },
                            onImportURI: { activeSheet = .importURI },
                            onAddManual: { activeSheet = .addManualNode }
                        )
                    }
                }
                .padding(.horizontal, OroSpacing.lg)
                .padding(.vertical, OroSpacing.md)
                .oroReadableWidth(OroLayout.compactReadableMaxWidth)
            }
            .background(OroPalette.groupedBackground)
            .navigationTitle("Oro Proxy")
            .sheet(
                item: $activeSheet,
                onDismiss: { appState.presentPendingVPNAuthorizationIfNeeded() },
                content: { sheet in
                    sheetContent(for: sheet)
                }
            )
            .confirmationDialog(
                "确认重置熔断保护？",
                isPresented: $showCircuitResetConfirmation,
                titleVisibility: .visible
            ) {
                Button("重置并允许重试", role: .destructive) {
                    appState.dismissAndResetCrashWarning()
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("建议先导出诊断包排查连续中断原因。重置后将立即允许重新建立代理连接。")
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
            AddSubscriptionSheet()
                .environment(appState)
        case .importURI:
            ImportURISheet()
                .environment(appState)
        case .addManualNode:
            AddManualNodeSheet()
                .environment(appState)
        case .qrScanner:
            QRScannerSheet { payload in
                Task { await appState.importScannedPayload(payload) }
            }
        }
    }
}

private struct HomeConnectionControlBody: View {
    @Environment(AppState.self) private var appState
    let onOpenOutboundPicker: @MainActor () -> Void

    var body: some View {
        VStack(spacing: OroSpacing.lg) {
            OroConnectionDial(
                state: appState.lifecycleState,
                isTCPFallback: appState.telemetry.isTCPFallbackActive,
                modeTitle: appState.config.settings.outboundMode.displayTitle,
                connectedSince: appState.connectedSince,
                activeNodeCount: appState.config.activeNodes.count,
                isTransitioning: appState.isTransitioning
            ) {
                Task { await appState.toggleConnection() }
            }

            HomeRoutingCard(onOpenOutboundPicker: onOpenOutboundPicker)

            if appState.isTunnelActive {
                HomeLiveSummaryCard()
            }
        }
    }
}

private struct HomeRoutingCard: View {
    @Environment(AppState.self) private var appState
    let onOpenOutboundPicker: @MainActor () -> Void

    var body: some View {
        OroSurfaceCard {
            VStack(alignment: .leading, spacing: OroSpacing.md) {
                Picker("代理模式", selection: outboundModeBinding) {
                    ForEach(OutboundMode.allCases) { mode in
                        Text(mode.shortTitle).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .sensoryFeedback(.selection, trigger: appState.config.settings.outboundMode)

                Divider()

                Button(action: onOpenOutboundPicker) {
                    HStack(spacing: OroSpacing.sm) {
                        Label("当前出口", systemImage: "point.topleft.down.to.point.bottomright.curvepath")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)

                        Spacer(minLength: OroSpacing.sm)

                        Text(routingExitLabel)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        if let delay = appState.telemetry.nodeDelays[appState.currentSelectedDefaultOutbound] {
                            LatencyBadgeView(delayMS: delay)
                        }

                        Image(systemName: "chevron.right")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.tertiary)
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: 36)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityHint("点按切换默认代理出口")
            }
        }
    }

    private var routingExitLabel: String {
        let member = OutboundDisplayName.displayName(for: appState.selectedDefaultMember)
        let resolved = OutboundDisplayName.displayName(for: appState.telemetry.resolvedDefaultNode)
        if appState.isTunnelActive, !appState.telemetry.resolvedDefaultNode.isEmpty, resolved != member {
            return "\(member) · \(resolved)"
        }
        return member
    }

    private var outboundModeBinding: Binding<OutboundMode> {
        Binding(
            get: { appState.config.settings.outboundMode },
            set: { newMode in
                Task { await appState.setOutboundMode(newMode) }
            }
        )
    }
}

private struct HomeLiveSummaryCard: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        let latest = appState.telemetry.latestTrafficSample
        let downRate = ByteRateFormatter.formatDecimalRate(latest?.downloadBytesPerSec ?? 0)
        let upRate = ByteRateFormatter.formatDecimalRate(latest?.uploadBytesPerSec ?? 0)
        let activeCount = appState.telemetry.coreStatus.activeConnections

        OroSurfaceCard {
            Button {
                appState.observabilitySegment = .overview
                appState.selectedTab = .observability
            } label: {
                HStack(spacing: OroSpacing.md) {
                    ViewThatFits(in: .horizontal) {
                        HStack(spacing: OroSpacing.lg) {
                            rateColumn(
                                symbol: "arrow.down",
                                value: downRate,
                                tint: OroPalette.downloadChart(for: colorScheme)
                            )
                            rateColumn(
                                symbol: "arrow.up",
                                value: upRate,
                                tint: OroPalette.uploadChart(for: colorScheme)
                            )
                            Text("\(activeCount) 条连接")
                                .font(.footnote.monospacedDigit())
                                .foregroundStyle(.secondary)
                        }

                        VStack(alignment: .leading, spacing: OroSpacing.xs) {
                            rateColumn(
                                symbol: "arrow.down",
                                value: downRate,
                                tint: OroPalette.downloadChart(for: colorScheme)
                            )
                            rateColumn(
                                symbol: "arrow.up",
                                value: upRate,
                                tint: OroPalette.uploadChart(for: colorScheme)
                            )
                        }
                    }

                    Spacer(minLength: OroSpacing.xs)

                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                }
                .frame(minHeight: 32)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("实时速率，下行 \(downRate)，上行 \(upRate)，\(activeCount) 条活跃连接")
            .accessibilityHint("点按查看实时速率曲线与链路详情")
        }
    }

    private func rateColumn(symbol: String, value: String, tint: Color) -> some View {
        HStack(spacing: 4) {
            Image(systemName: symbol)
                .font(.caption.weight(.bold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text(value)
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
        }
    }
}

private struct HomeOnboardingCanvas: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var isImportingClipboard = false

    let onScanQR: @MainActor () -> Void
    let onAddSubscription: @MainActor () -> Void
    let onImportURI: @MainActor () -> Void
    let onAddManual: @MainActor () -> Void

    var body: some View {
        VStack(spacing: OroSpacing.xl) {
            VStack(spacing: OroSpacing.sm) {
                Image(systemName: "shield.lefthalf.filled")
                    .font(.system(size: 44, weight: .medium))
                    .foregroundStyle(OroPalette.brand(for: colorScheme))
                    .padding(.top, OroSpacing.lg)
                    .accessibilityHidden(true)

                Text("添加首个节点以开始使用")
                    .font(.title3.weight(.semibold))
                    .multilineTextAlignment(.center)

                Text("支持直接粘贴订阅地址、节点链接或扫描二维码，导入后即可一键连接。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, OroSpacing.md)
            }

            OroSurfaceCard {
                VStack(spacing: OroSpacing.md) {
                    PasteButton(payloadType: String.self) { items in
                        guard let raw = items.first else { return }
                        Task { await handleClipboardImport(raw) }
                    }
                    .labelStyle(.titleAndIcon)
                    .buttonBorderShape(.roundedRectangle(radius: OroRadius.sm))
                    .tint(OroPalette.brand(for: colorScheme))
                    .disabled(isImportingClipboard)

                    if isImportingClipboard {
                        ProgressView("正在解析并导入…")
                            .font(.footnote)
                    } else {
                        Text("点击上方按钮将安全读取剪贴板，自动识别订阅地址或节点链接")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }
                }
                .frame(maxWidth: .infinity)
            }

            OroSurfaceCard(padding: 0) {
                VStack(spacing: 0) {
                    onboardingRow(title: "扫描二维码", symbol: "qrcode.viewfinder", action: onScanQR)
                    Divider().padding(.leading, 48)
                    onboardingRow(title: "添加订阅链接", symbol: "icloud.and.arrow.down", action: onAddSubscription)
                    Divider().padding(.leading, 48)
                    onboardingRow(title: "粘贴链接或批量导入", symbol: "link", action: onImportURI)
                    Divider().padding(.leading, 48)
                    onboardingRow(title: "手动填写节点", symbol: "slider.horizontal.3", action: onAddManual)
                }
            }
        }
    }

    private func onboardingRow(
        title: String,
        symbol: String,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: OroSpacing.md) {
                Image(systemName: symbol)
                    .font(.body.weight(.medium))
                    .foregroundStyle(OroPalette.brand(for: colorScheme))
                    .frame(width: 24)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.body)
                    .foregroundStyle(.primary)
                Spacer()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
            .padding(.horizontal, OroSpacing.lg)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    private func handleClipboardImport(_ raw: String) async {
        isImportingClipboard = true
        defer { isImportingClipboard = false }
        do {
            let summary = try await appState.importSmartPayload(raw)
            appState.bannerMessage = summary
            appState.presentPendingVPNAuthorizationIfNeeded()
        } catch {
            appState.lastErrorMessage = "剪贴板导入失败：\(error.localizedDescription)"
        }
    }
}
