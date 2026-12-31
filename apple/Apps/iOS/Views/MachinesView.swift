import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

enum IOSMachineSheet: Identifiable {
    case create
    case ownerKey(MeshCreateResponse)
    case join
    case invite(initialServerRole: Bool)
    case exitConfig(exitName: String, existing: MeshExitConfig?, relayCandidates: [MeshNodeView])

    var id: String {
        switch self {
        case .create: return "create"
        case let .ownerKey(res): return "ownerKey-\(res.network)"
        case .join: return "join"
        case let .invite(serverRole): return "invite-\(serverRole)"
        case let .exitConfig(exitName, existing, _):
            return "exit-\(existing?.id.uuidString ?? exitName)"
        }
    }
}

struct MachinesView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeSheet: IOSMachineSheet?
    @State private var confirmLeavePrimary = false

    private var hasJoinedNetwork: Bool {
        appState.meshStatus?.hasJoinedAnyNetwork ?? false
    }

    var body: some View {
        let lang = appState.config.settings.language
        NavigationStack {
            Group {
                if hasJoinedNetwork {
                    joinedContent(language: lang)
                } else {
                    MachinesOnboardingView(
                        language: lang,
                        onCreate: { activeSheet = .create },
                        onJoin: { activeSheet = .join }
                    )
                }
            }
            .background(TsubasaXPalette.canvasBackground(for: colorScheme).ignoresSafeArea())
            .navigationTitle("设备")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if hasJoinedNetwork {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            activeSheet = .invite(initialServerRole: false)
                        } label: {
                            Label(AppStrings.text(.meshAddDevice, language: lang), systemImage: "plus")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                }
            }
            .refreshable {
                await appState.refreshMeshStatus()
            }
            .task {
                if appState.isTunnelActive, appState.config.settings.mesh.enabled {
                    await appState.refreshMeshStatus(silent: true)
                }
            }
            .sheet(item: $activeSheet) { sheet in
                sheetView(for: sheet)
            }
            .confirmationDialog("退出当前设备网络？", isPresented: $confirmLeavePrimary, titleVisibility: .visible) {
                Button("确认退出", role: .destructive) {
                    Task { await appState.leaveMesh(id: nil) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("退出后将断开全部组网连接并清除已关联的出口。")
            }
        }
    }

    private func joinedContent(language: AppLanguage) -> some View {
        let exits = appState.config.settings.mesh.exits
        let shares = appState.meshStatus?.shares ?? []

        return ScrollView {
            VStack(spacing: 14) {
                if let primary = appState.meshStatus?.primary {
                    diagnosticCard(for: primary, language: language)
                    devicesCard(primary: primary, language: language)
                }
                if !exits.isEmpty { exitsCard(exits: exits) }
                sharesCard(shares: shares, language: language)
                MachinesConnectionOptionsCard(
                    enableDHT: dhtBinding,
                    hasPrimaryNetwork: appState.meshStatus?.primary != nil,
                    onLeavePrimary: { confirmLeavePrimary = true }
                )
            }
            .padding(.horizontal, TsubasaXSpacing.lg)
            .padding(.top, TsubasaXSpacing.sm)
            .padding(.bottom, 36)
            .tsubasaxReadableWidth()
        }
    }
}

private extension MachinesView {
    var dhtBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mesh.enableDHT },
            set: { appState.setMeshEnableDHT($0) }
        )
    }

    @ViewBuilder
    func diagnosticCard(for primary: MeshInstanceView, language: AppLanguage) -> some View {
        let diag = primary.connectivityDiagnostic(enableDHT: appState.config.settings.mesh.enableDHT)
        switch diag {
        case .healthy:
            EmptyView()
        case .needsDHT:
            TsubasaXActionBannerCard(
                style: .warning,
                symbol: "dot.radiowaves.left.and.right",
                title: "建议开启无服务器穿透",
                detail: AppStrings.text(.meshDiagnosticNeedsDHT, language: language),
                actionTitle: AppStrings.text(.meshDiagnosticEnableDHT, language: language),
                action: { appState.setMeshEnableDHT(true) }
            )
        case .suggestPublicAnchor:
            TsubasaXActionBannerCard(
                style: .info,
                symbol: "server.rack",
                title: "可添加公网服务器提升连通性",
                detail: AppStrings.text(.meshDiagnosticSuggestAnchor, language: language),
                actionTitle: AppStrings.text(.meshDiagnosticAddServer, language: language),
                action: { activeSheet = .invite(initialServerRole: true) }
            )
        }
    }

    func devicesCard(primary: MeshInstanceView, language: AppLanguage) -> some View {
        let activeNodes = primary.activeNodes
        return TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
                TsubasaXSectionHeader(
                    "我的设备",
                    count: activeNodes.count,
                    actionSymbol: "arrow.clockwise",
                    actionAccessibilityLabel: "刷新设备列表",
                    isLoading: appState.isRefreshingMesh,
                    action: { Task { await appState.refreshMeshStatus() } }
                )

                VStack(spacing: 0) {
                    ForEach(Array(activeNodes.enumerated()), id: \.element.id) { idx, node in
                        if idx > 0 { Divider() }
                        NavigationLink {
                            MachineDetailView(instance: primary, node: node).environment(appState)
                        } label: {
                            MachineListRow(node: node, instance: primary, language: language)
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    func exitsCard(exits: [MeshExitConfig]) -> some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
                TsubasaXSectionHeader("已添加的出口", count: exits.count)

                VStack(spacing: 0) {
                    ForEach(Array(exits.enumerated()), id: \.element.id) { idx, exit in
                        if idx > 0 { Divider() }
                        exitRow(exit)
                    }
                }
            }
        }
    }

    func sharesCard(shares: [MeshInstanceView], language: AppLanguage) -> some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
                TsubasaXSectionHeader("临时分享", count: shares.isEmpty ? nil : shares.count)

                VStack(spacing: 0) {
                    ForEach(shares) { share in
                        HStack(spacing: TsubasaXSpacing.md) {
                            TsubasaXIconBadge(
                                "clock.badge.checkmark",
                                tint: TsubasaXPalette.badgeGold(for: colorScheme),
                                size: 32,
                                style: .soft
                            )
                            VStack(alignment: .leading, spacing: 2) {
                                let activeNodes = share.activeNodes
                                let shareTitle = activeNodes.isEmpty
                                    ? "等待对端上线或已失效"
                                    : activeNodes.map { $0.displayTitle(language: language) }.joined(separator: ", ")
                                Text(shareTitle)
                                    .font(.subheadline.weight(.medium).monospaced())
                                    .foregroundStyle(.primary)
                                    .lineLimit(1)
                                Text("24 小时临时访问 · \(String(activeNodes.count)) 台设备")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                            Spacer(minLength: 8)
                            Button(role: .destructive) {
                                Task { await appState.leaveMesh(id: share.id) }
                            } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .font(.subheadline)
                                    .foregroundStyle(.secondary)
                                    .frame(width: 36, height: 36)
                                    .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("移除临时分享")
                        }
                        .padding(.vertical, 6)
                        Divider()
                    }

                    Button {
                        activeSheet = .join
                    } label: {
                        HStack(spacing: TsubasaXSpacing.md) {
                            TsubasaXIconBadge(
                                "qrcode.viewfinder",
                                tint: TsubasaXPalette.badgeBlue(for: colorScheme),
                                size: 30,
                                style: .soft
                            )
                            Text(AppStrings.text(.meshReceiveShare, language: language))
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Spacer(minLength: 8)
                            Image(systemName: "chevron.right")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.tertiary)
                        }
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    func exitRow(_ exit: MeshExitConfig) -> some View {
        let relayCandidates = appState.meshRelayCandidates(forExitName: exit.exitNode)
        return HStack(spacing: TsubasaXSpacing.md) {
            TsubasaXIconBadge(
                "arrow.up.forward.circle.fill",
                tint: TsubasaXPalette.badgeGreen(for: colorScheme),
                size: 32,
                style: .soft
            )
            VStack(alignment: .leading, spacing: 2) {
                Text(exit.tag).font(.subheadline.weight(.semibold)).lineLimit(1)
                Text(exit.routeSummary).font(.caption.monospaced()).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 8)
            if !relayCandidates.isEmpty {
                Button("路径") {
                    activeSheet = .exitConfig(exitName: exit.exitNode, existing: exit, relayCandidates: relayCandidates)
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Button(role: .destructive) {
                appState.removeMeshExit(id: exit.id)
            } label: {
                Image(systemName: "trash")
                    .font(.footnote)
                    .foregroundStyle(TsubasaXPalette.danger(for: colorScheme))
                    .frame(width: 36, height: 36)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("移除出口 \(exit.tag)")
        }
        .padding(.vertical, 6)
    }

    @ViewBuilder
    func sheetView(for sheet: IOSMachineSheet) -> some View {
        switch sheet {
        case .create:
            IOSMeshCreateSheet { activeSheet = .ownerKey($0) }.environment(appState)
        case let .ownerKey(created):
            IOSMeshOwnerKeySheet(created: created) { activeSheet = .invite(initialServerRole: false) }
                .environment(appState)
        case .join:
            IOSMeshJoinSheet().environment(appState)
        case let .invite(initialServerRole):
            let canManage = appState.meshStatus?.primary?.canManage ?? true
            IOSMeshInviteSheet(initialServerRole: initialServerRole, canManage: canManage).environment(appState)
        case let .exitConfig(exitName, existing, relayCandidates):
            IOSMeshExitSheet(exitName: exitName, existing: existing, relayCandidates: relayCandidates)
                .environment(appState)
        }
    }
}

private struct MachinesOnboardingView: View {
    @Environment(\.colorScheme) private var colorScheme

    let language: AppLanguage
    let onCreate: @MainActor () -> Void
    let onJoin: @MainActor () -> Void

    var body: some View {
        let brandTint = TsubasaXPalette.brand(for: colorScheme)
        ScrollView {
            VStack(spacing: 16) {
                TsubasaXHeroHeaderCard(
                    symbol: "laptopcomputer.and.iphone",
                    symbolTint: brandTint,
                    symbolStyle: .gradient,
                    title: AppStrings.text(.meshTitle, language: language),
                    subtitle: "将自有设备组成点对点私有网络，直接访问内网服务或按需使用远端出口。",
                    statusTitle: "端到端加密互联",
                    statusSymbol: "lock.shield.fill",
                    statusTint: brandTint
                )

                TsubasaXStepGuideCard(
                    title: "快速开始",
                    accent: brandTint,
                    steps: [
                        TsubasaXGuideStep(
                            number: 1,
                            title: "创建私有网络",
                            detail: AppStrings.text(.meshOnboardingStep1, language: language),
                            symbol: "plus.circle"
                        ),
                        TsubasaXGuideStep(
                            number: 2,
                            title: "扫码或粘贴邀请码",
                            detail: AppStrings.text(.meshOnboardingStep2, language: language),
                            symbol: "qrcode.viewfinder"
                        ),
                        TsubasaXGuideStep(
                            number: 3,
                            title: "直连服务与远端出口",
                            detail: AppStrings.text(.meshOnboardingStep3, language: language),
                            symbol: "bolt.horizontal.circle"
                        ),
                    ]
                )

                TsubasaXGlassContainer(spacing: 12) {
                    VStack(spacing: 10) {
                        TsubasaXHeroActionButton(
                            AppStrings.text(.meshCreateFirstDevice, language: language),
                            symbol: "plus.circle.fill",
                            prominence: .prominent,
                            action: onCreate
                        )
                        TsubasaXHeroActionButton(
                            AppStrings.text(.meshJoinExistingNetwork, language: language),
                            symbol: "qrcode.viewfinder",
                            prominence: .regular,
                            action: onJoin
                        )
                    }
                }
            }
            .padding(.horizontal, TsubasaXSpacing.lg)
            .padding(.top, TsubasaXSpacing.md)
            .padding(.bottom, 36)
            .tsubasaxReadableWidth()
        }
    }
}

private struct MachineListRow: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let node: MeshNodeView
    let instance: MeshInstanceView
    let language: AppLanguage

    var body: some View {
        let presence = instance.presenceState(for: node)
        let visual = MachinePresenceVisual.resolve(for: presence, colorScheme: colorScheme)
        let title = node.hasSyncedName ? node.name : node.displayTitle(language: language)
        let address = node.displayAddressSubtitle(presence: presence, language: language)
        let statusText = instance.pathSummary(for: node, language: language)

        HStack(spacing: TsubasaXSpacing.md) {
            TsubasaXIconBadge(node.deviceSymbolName, tint: visual.badgeTint, size: 36, style: .soft)

            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(address)
                    .font(.caption.monospaced())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)

                if dynamicTypeSize.isAccessibilitySize {
                    TsubasaXStatusPill(statusText, symbol: visual.symbol, tint: visual.tint)
                }
            }

            Spacer(minLength: 8)

            if !dynamicTypeSize.isAccessibilitySize {
                TsubasaXStatusPill(statusText, symbol: visual.symbol, tint: visual.tint)
            }

            Image(systemName: "chevron.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 8)
        .frame(minHeight: 56)
        .contentShape(Rectangle())
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(title)，\(statusText)，\(address)")
    }
}

private struct MachinesConnectionOptionsCard: View {
    @Environment(\.colorScheme) private var colorScheme

    @Binding var enableDHT: Bool
    let hasPrimaryNetwork: Bool
    let onLeavePrimary: @MainActor () -> Void

    var body: some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
                TsubasaXSectionHeader("连接选项")

                VStack(spacing: 0) {
                    HStack(spacing: TsubasaXSpacing.md) {
                        TsubasaXIconBadge(
                            "dot.radiowaves.left.and.right",
                            tint: TsubasaXPalette.badgeBlue(for: colorScheme),
                            size: 30,
                            style: .soft
                        )
                        Toggle(isOn: $enableDHT) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("无服务器穿透（DHT）")
                                    .font(.subheadline.weight(.medium))
                                Text("无公网锚点时辅助直连，略增扩展内存占用")
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                            }
                        }
                        .tint(TsubasaXPalette.brand(for: colorScheme))
                    }
                    .padding(.vertical, 6)

                    if hasPrimaryNetwork {
                        Divider()
                        Button(role: .destructive, action: onLeavePrimary) {
                            HStack(spacing: TsubasaXSpacing.md) {
                                TsubasaXIconBadge(
                                    "rectangle.portrait.and.arrow.right",
                                    tint: TsubasaXPalette.badgeRed(for: colorScheme),
                                    size: 30,
                                    style: .soft
                                )
                                Text("退出当前网络")
                                    .font(.subheadline.weight(.medium))
                                    .foregroundStyle(TsubasaXPalette.danger(for: colorScheme))
                                Spacer(minLength: 8)
                            }
                            .frame(minHeight: 46)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }
}
