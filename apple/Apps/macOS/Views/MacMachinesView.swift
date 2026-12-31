import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacMachinesView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var appState: MacAppState
    @State private var activeSheet: MacMachineActiveSheet?
    @State private var confirmLeavePrimary = false

    private var hasJoinedNetwork: Bool {
        appState.meshStatus?.hasJoinedAnyNetwork ?? false
    }

    var body: some View {
        let lang = appState.config.settings.language
        MacPageScaffold(title: MacNavigationTab.machines.title) {
            toolbar
        } content: {
            VStack(spacing: 0) {
                if appState.activeInboundMode != .tun {
                    MacMeshSystemProxyNoticeBar(
                        language: lang,
                        isDisabled: appState.isTransitioning
                    ) {
                        Task { await appState.switchInboundMode(.tun) }
                    }
                    sectionDivider
                }
                if let primary = appState.meshStatus?.primary {
                    let diag = primary.connectivityDiagnostic(enableDHT: appState.config.settings.mesh.enableDHT)
                    if diag != .healthy {
                        MacMeshDiagnosticBanner(
                            diagnostic: diag,
                            language: lang,
                            isDisabled: appState.isTransitioning,
                            onEnableDHT: {
                                Task { await appState.setMeshEnableDHT(true) }
                            },
                            onAddServer: {
                                activeSheet = .invite(initialServerRole: true)
                            }
                        )
                        sectionDivider
                    }
                }
                if hasJoinedNetwork {
                    joinedWorkspace
                } else {
                    MacMeshOnboardingView(
                        language: lang,
                        onCreate: { activeSheet = .create },
                        onJoin: { activeSheet = .join }
                    )
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(MacPalette.cardSurface(scheme))
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 14, style: .continuous)
                    .strokeBorder(MacPalette.separator(scheme), lineWidth: 0.75)
            )
            .padding(.horizontal, MacLayout.pageHorizontalPadding)
            .padding(.bottom, MacLayout.pageBottomPadding)
            .animation(MacMotion.sidebar, value: appState.isMeshInspectorPresented)
        }
        .task {
            if appState.isActive, appState.config.settings.mesh.enabled {
                await appState.refreshMeshStatus(silent: true)
            }
        }
        .sheet(item: $activeSheet) { sheet in
            sheetBody(for: sheet)
        }
        .confirmationDialog("退出当前设备网络？", isPresented: $confirmLeavePrimary, titleVisibility: .visible) {
            Button("确认退出", role: .destructive) {
                Task { await appState.leaveMesh(id: nil) }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("退出后将断开全部组网连接并清除本机关联的出口配置。")
        }
    }

    private var toolbar: some View {
        let lang = appState.config.settings.language
        return HStack(spacing: 8) {
            if hasJoinedNetwork {
                Button {
                    activeSheet = .invite(initialServerRole: false)
                } label: {
                    Label(AppStrings.text(.meshAddDevice, language: lang), systemImage: "plus")
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)

                MacGlassIconGroup(height: 28) {
                    MacGlassIconButton(
                        systemImage: "tray.and.arrow.down",
                        help: AppStrings.text(.meshReceiveShare, language: lang),
                        fontSize: 12.5
                    ) {
                        activeSheet = .join
                    }
                    MacGlassIconButton(
                        systemImage: "arrow.clockwise",
                        help: "刷新设备状态",
                        fontSize: 12.5
                    ) {
                        Task { await appState.refreshMeshStatus() }
                    }
                    .disabled(appState.isRefreshingMesh || !appState.isActive)
                    MacGlassIconButton(
                        systemImage: "sidebar.right",
                        help: "切换设备详情检视器",
                        fontSize: 12.5,
                        isHighlighted: appState.isMeshInspectorPresented
                    ) {
                        appState.isMeshInspectorPresented.toggle()
                    }
                }
            }
        }
    }

    private var joinedWorkspace: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let primary = appState.meshStatus?.primary {
                        primaryMachinesSection(primary)
                    }
                    if !appState.config.settings.mesh.exits.isEmpty {
                        exitsSection
                    }
                    if let shares = appState.meshStatus?.shares, !shares.isEmpty {
                        sharesSection(shares)
                    }
                    networkSettingsSection
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            if appState.isMeshInspectorPresented, let primary = appState.meshStatus?.primary {
                Rectangle()
                    .fill(MacPalette.separator(scheme))
                    .frame(width: 0.5)
                MacMachineInspectorPanel(
                    appState: appState,
                    instance: primary,
                    node: appState.selectedMeshNode,
                    onShare: { activeSheet = .share($0) },
                    onEdit: { activeSheet = .edit($0) },
                    onRevoke: { activeSheet = .revoke($0) },
                    onConfigureExit: { node in
                        activeSheet = .exitConfig(
                            exitName: node.name,
                            existing: appState.meshExitConfig(for: node),
                            relayCandidates: primary.relayCandidates(for: node)
                        )
                    }
                )
                .frame(width: 316)
                .background(MacPalette.windowBackground(scheme))
                .transition(.move(edge: .trailing).combined(with: .opacity))
            }
        }
    }

    private func primaryMachinesSection(_ instance: MeshInstanceView) -> some View {
        let activeNodes = instance.activeNodes
        return VStack(alignment: .leading, spacing: 0) {
            sectionHeader(
                title: "我的设备",
                trailing: "\(activeNodes.count) 台"
            )
            ForEach(Array(activeNodes.enumerated()), id: \.element.id) { idx, node in
                if idx > 0 {
                    rowDivider
                }
                machineRow(node: node, instance: instance)
            }
            sectionDivider
        }
    }

    private func machineRow(node: MeshNodeView, instance: MeshInstanceView) -> some View {
        let lang = appState.config.settings.language
        let isSelected = appState.selectedMeshNode?.id == node.id
        let presence = instance.presenceState(for: node)
        let visual = MacMeshPresenceVisual.resolve(for: presence, scheme: scheme)
        let statusText = instance.pathSummary(for: node, language: lang)
        let roles = MacMeshRoleHelper.deduplicatedRoles(for: node, in: instance, statusText: statusText)
        let displayName = node.hasSyncedName ? node.name : node.displayTitle(language: lang)

        return Button {
            appState.selectedMeshNodeID = node.id
            if !appState.isMeshInspectorPresented {
                appState.isMeshInspectorPresented = true
            }
        } label: {
            HStack(spacing: 11) {
                TsubasaXIconBadge(node.deviceSymbolName, tint: visual.badgeTint, size: 32, style: .soft)

                VStack(alignment: .leading, spacing: 2.5) {
                    Text(displayName)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .lineLimit(1)

                    HStack(spacing: 5) {
                        Text(node.displayAddressSubtitle(presence: presence, language: lang))
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .lineLimit(1)
                        if !roles.isEmpty {
                            Text("·")
                                .font(.system(size: 11))
                                .foregroundStyle(MacPalette.tertiaryText(scheme))
                            Text(roles.joined(separator: " · "))
                                .font(.system(size: 11))
                                .foregroundStyle(MacPalette.tertiaryText(scheme))
                                .lineLimit(1)
                        }
                    }
                }

                Spacer(minLength: 10)

                TsubasaXStatusPill(statusText, symbol: visual.symbol, tint: visual.tint)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(
                isSelected ? MacPalette.brand(scheme).opacity(scheme == .dark ? 0.16 : 0.085) : .clear
            )
            .overlay(alignment: .leading) {
                if isSelected {
                    Capsule()
                        .fill(MacPalette.brand(scheme))
                        .frame(width: 3, height: 22)
                        .padding(.leading, 3)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension MacMachinesView {
    var exitsSection: some View {
        let exits = appState.config.settings.mesh.exits
        return VStack(alignment: .leading, spacing: 0) {
            sectionHeader(
                title: "已添加的出口",
                trailing: "\(exits.count) 个"
            )
            ForEach(Array(exits.enumerated()), id: \.element.id) { idx, exit in
                if idx > 0 {
                    rowDivider
                }
                let relayCandidates = appState.meshRelayCandidates(forExitName: exit.exitNode)
                HStack(spacing: 10) {
                    TsubasaXIconBadge(
                        "arrow.up.forward.circle",
                        tint: MacPalette.connected(scheme),
                        size: 28,
                        style: .soft
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text(exit.tag)
                            .font(.system(size: 12.5, weight: .medium))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                            .lineLimit(1)
                        Text(exit.routeSummary)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .lineLimit(1)
                    }
                    Spacer()
                    if !relayCandidates.isEmpty {
                        Button("路径") {
                            activeSheet = .exitConfig(
                                exitName: exit.exitNode,
                                existing: exit,
                                relayCandidates: relayCandidates
                            )
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button("移出") {
                        Task { await appState.removeMeshExit(id: exit.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
            sectionDivider
        }
    }

    func sharesSection(_ shares: [MeshInstanceView]) -> some View {
        let lang = appState.config.settings.language
        return VStack(alignment: .leading, spacing: 0) {
            sectionHeader(title: "收到的临时分享", trailing: "\(shares.count) 项")
            ForEach(Array(shares.enumerated()), id: \.element.id) { idx, share in
                if idx > 0 {
                    rowDivider
                }
                HStack(spacing: 10) {
                    TsubasaXIconBadge("person.2", tint: MacPalette.brand(scheme), size: 28, style: .soft)
                    VStack(alignment: .leading, spacing: 2) {
                        let activeNodes = share.activeNodes
                        let shareTitle = activeNodes.isEmpty
                            ? "等待对端上线或已失效"
                            : activeNodes.map { $0.displayTitle(language: lang) }.joined(separator: ", ")
                        Text(shareTitle)
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                            .lineLimit(1)
                        Text("24 小时临时访问 · \(activeNodes.count) 台设备")
                            .font(.system(size: 11))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                    }
                    Spacer()
                    Button("移除") {
                        Task { await appState.leaveMesh(id: share.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 9)
            }
            sectionDivider
        }
    }

    var networkSettingsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(title: "网络设置", trailing: nil)
            settingToggleRow(
                title: "共享本机服务",
                subtitle: "允许同网络其他设备访问本机监听的非回环端口",
                isOn: appState.config.settings.mesh.exposeLocalPorts
            ) { enabled in
                Task { await appState.setMeshExposeLocalPorts(enabled) }
            }
            rowDivider
            settingToggleRow(
                title: "无服务器穿透 (DHT)",
                subtitle: "缺少固定公网中转节点时自动尝试点对点发现",
                isOn: appState.config.settings.mesh.enableDHT
            ) { enabled in
                Task { await appState.setMeshEnableDHT(enabled) }
            }
            if appState.meshStatus?.primary != nil {
                rowDivider
                HStack {
                    Text("退出当前网络")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MacPalette.danger(scheme))
                    Spacer()
                    MacSmallButton(title: "退出当前网络", role: .destructive) {
                        confirmLeavePrimary = true
                    }
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
            }
        }
    }

    func settingToggleRow(
        title: String,
        subtitle: String,
        isOn: Bool,
        onToggle: @escaping (Bool) -> Void
    ) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text(subtitle)
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
            }
            Spacer()
            MacToggleSwitch(label: title, isOn: isOn, onToggle: onToggle)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    func sectionHeader(title: String, trailing: String?) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            Spacer()
            if let trailing {
                Text(trailing)
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 12)
        .padding(.bottom, 6)
    }

    var rowDivider: some View {
        Rectangle()
            .fill(MacPalette.separator(scheme))
            .frame(height: 0.5)
            .padding(.leading, 16)
    }

    var sectionDivider: some View {
        Rectangle()
            .fill(MacPalette.separator(scheme))
            .frame(height: 0.5)
    }

    @ViewBuilder
    func sheetBody(for sheet: MacMachineActiveSheet) -> some View {
        switch sheet {
        case .create:
            MacMeshCreateSheet(appState: appState) { created in
                activeSheet = .ownerKey(created)
            }
        case let .ownerKey(created):
            MacMeshOwnerKeySheet(
                created: created,
                language: appState.config.settings.language,
                onCopy: { text, msg in
                    appState.copyText(text, toastMessage: msg)
                },
                onAddOtherDevice: {
                    activeSheet = .invite(initialServerRole: false)
                }
            )
        case .join:
            MacMeshJoinSheet(appState: appState)
        case let .invite(initialServerRole):
            let canManage = appState.meshStatus?.primary?.canManage ?? true
            MacMeshInviteSheet(
                appState: appState,
                initialServerRole: initialServerRole,
                canManage: canManage
            )
        case let .share(node):
            MacMeshShareSheet(appState: appState, node: node)
        case let .edit(node):
            MacMeshEditNodeSheet(appState: appState, node: node)
        case let .revoke(node):
            MacMeshRevokeSheet(appState: appState, node: node)
        case let .exitConfig(exitName, existing, relayCandidates):
            MacMeshExitSheet(
                appState: appState,
                exitName: exitName,
                existing: existing,
                relayCandidates: relayCandidates
            )
        }
    }
}
