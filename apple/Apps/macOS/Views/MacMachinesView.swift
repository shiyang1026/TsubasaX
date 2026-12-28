import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

enum MacMachineActiveSheet: Identifiable {
    case create
    case join
    case invite
    case ownerKey(MeshCreateResponse)
    case share(MeshNodeView)
    case edit(MeshNodeView)
    case revoke(MeshNodeView)
    case exitConfig(exitName: String, existing: MeshExitConfig?, relayCandidates: [MeshNodeView])

    var id: String {
        switch self {
        case .create: return "create"
        case .join: return "join"
        case .invite: return "invite"
        case let .ownerKey(res): return "ownerKey-\(res.network)"
        case let .share(node): return "share-\(node.id)"
        case let .edit(node): return "edit-\(node.id)"
        case let .revoke(node): return "revoke-\(node.id)"
        case let .exitConfig(exitName, existing, _):
            return "exit-\(existing?.id.uuidString ?? exitName)"
        }
    }
}

struct MacMachinesView: View {
    @Environment(\.colorScheme) private var scheme
    @Bindable var appState: MacAppState
    @State private var activeSheet: MacMachineActiveSheet?
    @State private var confirmLeavePrimary = false

    private var hasJoinedNetwork: Bool {
        appState.meshStatus?.hasJoinedAnyNetwork ?? false
    }

    var body: some View {
        MacPageScaffold(title: MacNavigationTab.machines.title) {
            toolbar
        } content: {
            VStack(spacing: 0) {
                if appState.activeInboundMode != .tun {
                    systemProxyNoticeBar
                    sectionDivider
                }
                if hasJoinedNetwork {
                    joinedWorkspace
                } else {
                    unjoinedOnboarding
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
        HStack(spacing: 10) {
            if hasJoinedNetwork {
                MacGlassIconGroup(height: 28) {
                    MacGlassIconButton(systemImage: "person.badge.plus", help: "邀请新设备", fontSize: 12.5) {
                        activeSheet = .invite
                    }
                    MacGlassIconButton(systemImage: "link.badge.plus", help: "加入或接收分享", fontSize: 12.5) {
                        activeSheet = .join
                    }
                    MacGlassIconButton(systemImage: "arrow.clockwise", help: "刷新设备状态", fontSize: 12.5) {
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

    private var unjoinedOnboarding: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            VStack(spacing: 6) {
                Text("私有设备组网")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("将自有设备组成点对点私有网络，互访内网服务或按需共享出口。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
            }
            HStack(spacing: 10) {
                Button("创建网络") {
                    activeSheet = .create
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button("加入或接收分享") {
                    activeSheet = .join
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            Spacer()
        }
        .padding(32)
    }

    private var joinedWorkspace: some View {
        HStack(spacing: 0) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    if let primary = appState.meshStatus?.primary {
                        primaryMachinesSection(primary)
                    }
                    if let shares = appState.meshStatus?.shares, !shares.isEmpty {
                        sharesSection(shares)
                    }
                    exitsSection
                    localSharingAndSettingsSection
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
                .frame(width: 280)
                .background(MacPalette.windowBackground(scheme))
            }
        }
    }

    private func primaryMachinesSection(_ instance: MeshInstanceView) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(
                title: "我的设备",
                trailing: "\(instance.nodes.count) 台"
            )
            ForEach(Array(instance.nodes.enumerated()), id: \.element.id) { idx, node in
                if idx > 0 {
                    rowDivider
                }
                machineRow(node: node, instance: instance)
            }
            sectionDivider
        }
    }

    private func machineRow(node: MeshNodeView, instance: MeshInstanceView) -> some View {
        let isSelected = appState.selectedMeshNode?.id == node.id
        let isOnline = instance.isNodeOnline(node)
        let dotColor = isOnline ? MacPalette.connected(scheme) : MacPalette.tertiaryText(scheme)
        return Button {
            appState.selectedMeshNodeID = node.id
            if !appState.isMeshInspectorPresented {
                appState.isMeshInspectorPresented = true
            }
        } label: {
            HStack(spacing: 10) {
                Circle()
                    .fill(dotColor)
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 2.5) {
                    HStack(spacing: 8) {
                        Text(node.internalHostname)
                            .font(.system(size: 13, weight: .medium, design: .monospaced))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                            .lineLimit(1)
                        Spacer(minLength: 8)
                        Text(instance.pathSummary(for: node))
                            .font(.system(size: 11.5).monospacedDigit())
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .lineLimit(1)
                    }
                    HStack(spacing: 8) {
                        Text(node.inside.isEmpty ? "分配中" : node.inside)
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MacPalette.tertiaryText(scheme))
                        Text(instance.roleSummary(for: node))
                            .font(.system(size: 11))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .lineLimit(1)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
            .background(isSelected ? MacPalette.brand(scheme).opacity(scheme == .dark ? 0.16 : 0.09) : .clear)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

private extension MacMachinesView {
    func sharesSection(_ shares: [MeshInstanceView]) -> some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(title: "收到的临时分享", trailing: "\(shares.count) 项")
            ForEach(Array(shares.enumerated()), id: \.element.id) { idx, share in
                if idx > 0 {
                    rowDivider
                }
                HStack(spacing: 10) {
                    Circle()
                        .fill(MacPalette.brand(scheme))
                        .frame(width: 7, height: 7)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(share.nodes.map(\.internalHostname).joined(separator: ", "))
                            .font(.system(size: 12.5, design: .monospaced))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                            .lineLimit(1)
                        Text("24 小时临时访问 · \(share.nodes.count) 台设备")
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

    var exitsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(
                title: "已添加的出口设备（出站）",
                trailing: "\(appState.config.settings.mesh.exits.count) 个"
            )
            if appState.config.settings.mesh.exits.isEmpty {
                Text("在上方选择具备出口权限的设备后，可在右侧详情中一键添加为代理出口。")
                    .font(.system(size: 12))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
            } else {
                ForEach(Array(appState.config.settings.mesh.exits.enumerated()), id: \.element.id) { idx, exit in
                    if idx > 0 {
                        rowDivider
                    }
                    let relayCandidates = appState.meshRelayCandidates(forExitName: exit.exitNode)
                    HStack(spacing: 10) {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(exit.tag)
                                .font(.system(size: 12.5, weight: .medium))
                                .foregroundStyle(MacPalette.primaryText(scheme))
                            Text(exit.routeSummary)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MacPalette.secondaryText(scheme))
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
            }
            sectionDivider
        }
    }

    var localSharingAndSettingsSection: some View {
        VStack(alignment: .leading, spacing: 0) {
            sectionHeader(title: "本机服务共享与穿透（入站与连接）", trailing: nil)
            settingToggleRow(
                title: "共享本机服务",
                subtitle: "允许同网络其他设备访问本机监听的局域网端口",
                isOn: appState.config.settings.mesh.exposeLocalPorts
            ) { enabled in
                Task { await appState.setMeshExposeLocalPorts(enabled) }
            }
            rowDivider
            settingToggleRow(
                title: AppStrings.text(.meshRemoteAllowToggle, language: appState.config.settings.language),
                subtitle: "默认关闭；仅授予已授权的管理设备查看状态与切换出口（含 1 分钟失联自动回滚）",
                isOn: appState.config.settings.mesh.allowRemoteManage
            ) { enabled in
                Task { await appState.setMeshAllowRemoteManage(enabled) }
            }
            rowDivider
            settingToggleRow(
                title: "无服务器穿透",
                subtitle: "缺少固定公网中转节点时自动尝试点对点发现",
                isOn: appState.config.settings.mesh.enableDHT
            ) { enabled in
                Task { await appState.setMeshEnableDHT(enabled) }
            }
            if appState.meshStatus?.primary != nil {
                rowDivider
                HStack {
                    Text("退出当前私有网络")
                        .font(.system(size: 12.5))
                        .foregroundStyle(MacPalette.danger(scheme))
                    Spacer()
                    Button("退出网络", role: .destructive) {
                        confirmLeavePrimary = true
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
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

    var systemProxyNoticeBar: some View {
        let lang = appState.config.settings.language
        return HStack(spacing: 10) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(MacPalette.warning(scheme))
            Text(AppStrings.text(.meshSystemProxyNotice, language: lang))
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(AppStrings.text(.meshSwitchToTUNAction, language: lang)) {
                Task { await appState.switchInboundMode(.tun) }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(appState.isTransitioning)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(MacPalette.warning(scheme).opacity(scheme == .dark ? 0.12 : 0.08))
    }

    @ViewBuilder
    func sheetBody(for sheet: MacMachineActiveSheet) -> some View {
        switch sheet {
        case .create:
            MacMeshCreateSheet(appState: appState) { created in
                activeSheet = .ownerKey(created)
            }
        case let .ownerKey(created):
            MacMeshOwnerKeySheet(created: created) { text, msg in
                appState.copyText(text, toastMessage: msg)
            }
        case .join:
            MacMeshJoinSheet(appState: appState)
        case .invite:
            MacMeshInviteSheet(appState: appState)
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
