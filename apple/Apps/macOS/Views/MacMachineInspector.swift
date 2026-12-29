import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct MacMachineInspectorPanel: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    let instance: MeshInstanceView
    let node: MeshNodeView?
    let onShare: (MeshNodeView) -> Void
    let onEdit: (MeshNodeView) -> Void
    let onRevoke: (MeshNodeView) -> Void
    let onConfigureExit: (MeshNodeView) -> Void

    @State private var showSystemDaemons = false

    var body: some View {
        if let node {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    header(node)
                    addressSection(node)
                    if node.id != instance.selfID, node.isExitCapable {
                        exitActionSection(node)
                    }
                    servicesSection(node)
                    if node.id != instance.selfID {
                        remoteViewSection(node)
                    }
                    if !node.behind.isEmpty {
                        subnetsSection(node)
                    }
                    managementActions(node)
                }
                .padding(16)
            }
            .onChange(of: node.id) { _, _ in
                showSystemDaemons = false
            }
        } else {
            VStack(spacing: 8) {
                Spacer()
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 22, weight: .light))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                Text("未选择设备")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("点选左侧设备查看地址、可用服务与分享操作")
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .multilineTextAlignment(.center)
                Spacer()
            }
            .padding(20)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func header(_ node: MeshNodeView) -> some View {
        let lang = appState.config.settings.language
        let presence = instance.presenceState(for: node)
        let visual = MacMeshPresenceVisual.resolve(for: presence, scheme: scheme)
        let statusText = instance.pathSummary(for: node, language: lang)
        let roleBadges = MacMeshRoleHelper.deduplicatedRoles(
            for: node,
            in: instance,
            statusText: statusText
        )
        let title = node.hasSyncedName ? node.name : node.displayTitle(language: lang)

        return HStack(alignment: .center, spacing: 11) {
            TsubasaXIconBadge(node.deviceSymbolName, tint: visual.badgeTint, size: 38, style: .soft)

            VStack(alignment: .leading, spacing: 5) {
                Text(title)
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .lineLimit(1)

                HStack(spacing: 5) {
                    TsubasaXStatusPill(statusText, symbol: visual.symbol, tint: visual.tint)
                    ForEach(roleBadges, id: \.self) { badge in
                        MacCapabilityTag(text: badge, tint: MacPalette.secondaryText(scheme))
                    }
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func addressSection(_ node: MeshNodeView) -> some View {
        let lang = appState.config.settings.language
        let presence = instance.presenceState(for: node)
        let hostnameValue = node.hasSyncedName ? node.internalHostname : node.displayTitle(language: lang)
        let ipValue = node.inside.isEmpty
            ? node.displayAddressSubtitle(presence: presence, language: lang)
            : node.inside

        return VStack(alignment: .leading, spacing: 0) {
            addressRow(
                label: "内网域名",
                value: hostnameValue,
                isPrimary: node.hasSyncedName,
                onCopy: node.hasSyncedName
                    ? {
                        appState.copyText(node.internalHostname, toastMessage: "已复制 \(node.internalHostname)")
                    }
                    : nil
            )
            Rectangle()
                .fill(MacPalette.separator(scheme))
                .frame(height: 0.5)
                .padding(.horizontal, 11)
            addressRow(
                label: "内网 IP",
                value: ipValue,
                isPrimary: !node.inside.isEmpty,
                onCopy: node.inside.isEmpty
                    ? nil
                    : {
                        appState.copyText(node.inside, toastMessage: "已复制 \(node.inside)")
                    }
            )
        }
        .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(MacPalette.separator(scheme), lineWidth: 0.5)
        )
    }

    private func addressRow(
        label: String,
        value: String,
        isPrimary: Bool,
        onCopy: (() -> Void)?
    ) -> some View {
        HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 2.5) {
                Text(label)
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                Text(value)
                    .font(.system(size: 12, weight: .medium, design: .monospaced))
                    .foregroundStyle(isPrimary ? MacPalette.primaryText(scheme) : MacPalette.secondaryText(scheme))
                    .textSelection(.enabled)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Spacer(minLength: 4)
            if let onCopy {
                MacInspectorIconButton(
                    systemImage: "doc.on.doc",
                    tint: MacPalette.secondaryText(scheme),
                    help: "复制\(label)",
                    action: onCopy
                )
            }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 8.5)
    }

    private func exitActionSection(_ node: MeshNodeView) -> some View {
        let lang = appState.config.settings.language
        let existing = appState.meshExitConfig(for: node)
        let relayCandidates = instance.relayCandidates(for: node)
        return VStack(alignment: .leading, spacing: 6) {
            sectionTitle("出站出口")
            if let existing {
                Text(existing.routeSummary)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                Text(AppStrings.text(.meshExitSwitchHint, language: lang))
                    .font(.system(size: 10.5))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                HStack(spacing: 6) {
                    if !relayCandidates.isEmpty {
                        Button("修改路径") {
                            onConfigureExit(node)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                    Button("移出出口") {
                        Task { await appState.removeMeshExit(id: existing.id) }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            } else if relayCandidates.isEmpty {
                Button("一键添加为代理出口") {
                    Task { await appState.saveMeshExit(exitName: node.name, viaNode: "") }
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(AppStrings.text(.meshExitSwitchHint, language: lang))
                    .font(.system(size: 10.5))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            } else {
                Button("添加为代理出口…") {
                    onConfigureExit(node)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.small)
                .frame(maxWidth: .infinity, alignment: .leading)
                Text(AppStrings.text(.meshExitSwitchHint, language: lang))
                    .font(.system(size: 10.5))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
        }
    }
}

private extension MacMachineInspectorPanel {
    func servicesSection(_ node: MeshNodeView) -> some View {
        let isSelf = node.id == instance.selfID
        let lang = appState.config.settings.language
        let things = appState.meshNodeThings[node.name] ?? []
        let isLoading = appState.loadingMeshThingsNode == node.name
        let host = node.hasSyncedName ? node.internalHostname : node.inside
        let partitioned = MeshServicePresentation.partition(things, host: host)

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                sectionTitle(isSelf ? AppStrings.text(.meshLocalServicesTitle, language: lang) : "可用服务端口")
                if !things.isEmpty {
                    Text("\(things.count)")
                        .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }
                Spacer()
                if !isSelf || appState.config.settings.mesh.exposeLocalPorts {
                    MacInspectorRefreshControl(isLoading: isLoading, help: "刷新服务端口") {
                        Task { await appState.loadMeshNodeThings(nodeName: node.name) }
                    }
                }
            }

            if isSelf, !appState.config.settings.mesh.exposeLocalPorts {
                Text("当前未开启本机服务共享；开启后网内其他设备可访问本机非回环端口。")
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                    .fixedSize(horizontal: false, vertical: true)
                Button("开启本机服务共享") {
                    Task { await appState.setMeshExposeLocalPorts(true) }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            } else {
                if isSelf {
                    Text(AppStrings.text(.meshLocalServicesLoopbackHint, language: lang))
                        .font(.system(size: 10.5))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                        .fixedSize(horizontal: false, vertical: true)
                }
                if things.isEmpty {
                    emptyServicesMessage(isSelf: isSelf, isLoading: isLoading)
                } else {
                    if !partitioned.primary.isEmpty {
                        MacMeshServiceListCard(items: partitioned.primary) { payload in
                            appState.copyText(payload, toastMessage: "已复制 \(payload)")
                        }
                    } else {
                        Text("未发现用户应用端口，仅检测到系统后台端口。")
                            .font(.system(size: 11))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                    }

                    if !partitioned.systemDaemons.isEmpty {
                        DisclosureGroup(
                            "系统后台端口 (\(partitioned.systemDaemons.count))",
                            isExpanded: $showSystemDaemons
                        ) {
                            MacMeshServiceListCard(items: partitioned.systemDaemons) { payload in
                                appState.copyText(payload, toastMessage: "已复制 \(payload)")
                            }
                            .padding(.top, 6)
                        }
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                    }
                }
            }
        }
        .task(id: "\(node.id)-\(appState.config.settings.mesh.exposeLocalPorts)") {
            let shouldAutoLoad = appState.isActive
                && !node.name.isEmpty
                && appState.meshNodeThings[node.name] == nil
                && ((isSelf && appState.config.settings.mesh.exposeLocalPorts)
                    || (!isSelf && instance.isNodeOnline(node)))
            if shouldAutoLoad {
                await appState.loadMeshNodeThings(nodeName: node.name, silent: true)
            }
        }
    }

    func emptyServicesMessage(isSelf: Bool, isLoading: Bool) -> some View {
        let text = if isLoading {
            "正在探测开放端口…"
        } else if isSelf {
            "暂未检测到对外监听的非回环端口"
        } else {
            "暂未发现开放服务，点击右上角刷新探测"
        }
        return Text(text)
            .font(.system(size: 11))
            .foregroundStyle(MacPalette.tertiaryText(scheme))
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 4)
    }

    func subnetsSection(_ node: MeshNodeView) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("后方局域网网段")
            VStack(alignment: .leading, spacing: 4) {
                ForEach(node.behind, id: \.self) { cidr in
                    HStack(spacing: 6) {
                        Text(cidr)
                            .font(.system(size: 11.5, design: .monospaced))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                            .textSelection(.enabled)
                        Spacer()
                        MacInspectorIconButton(
                            systemImage: "doc.on.doc",
                            tint: MacPalette.secondaryText(scheme),
                            help: "复制网段"
                        ) {
                            appState.copyText(cidr, toastMessage: "已复制 \(cidr)")
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    func managementActions(_ node: MeshNodeView) -> some View {
        let isSelf = node.id == instance.selfID
        let lang = appState.config.settings.language
        return VStack(alignment: .leading, spacing: 7) {
            sectionTitle("操作与管理")

            if isSelf {
                HStack(spacing: 8) {
                    VStack(alignment: .leading, spacing: 1.5) {
                        Text(AppStrings.text(.meshRemoteAllowToggle, language: lang))
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                        Text("允许授权管理设备远程观测与切换出口")
                            .font(.system(size: 10.5))
                            .foregroundStyle(MacPalette.tertiaryText(scheme))
                    }
                    Spacer(minLength: 6)
                    MacToggleSwitch(
                        label: AppStrings.text(.meshRemoteAllowToggle, language: lang),
                        isOn: appState.config.settings.mesh.allowRemoteManage
                    ) { enabled in
                        Task { await appState.setMeshAllowRemoteManage(enabled) }
                    }
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
            }

            HStack(spacing: 6) {
                Button("临时分享") {
                    onShare(node)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                Button("编辑权限") {
                    onEdit(node)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)

                if !isSelf {
                    Button("吊销权限", role: .destructive) {
                        onRevoke(node)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
        }
    }

    func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(MacPalette.secondaryText(scheme))
    }

    func remoteViewSection(_ node: MeshNodeView) -> some View {
        let snapshot = appState.meshRemoteSnapshots[node.name]
        let isLoading = appState.loadingMeshRemoteNode == node.name
        let isSwitching = appState.switchingMeshRemoteNode == node.name
        let lang = appState.config.settings.language
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle(AppStrings.text(.meshRemoteSection, language: lang))
                Spacer()
                MacInspectorRefreshControl(isLoading: isLoading || isSwitching, help: "刷新远端状态") {
                    Task { await appState.loadMeshRemoteOverview(nodeName: node.name) }
                }
            }
            if let snapshot {
                if snapshot.remoteManageDisabled {
                    Text(AppStrings.text(.meshRemoteDisabled, language: lang))
                        .font(.system(size: 11))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                } else if let serverObs = snapshot.serverObservation {
                    kvStaticRow(key: "节点类型", value: "服务端（只读观测）")
                    kvStaticRow(key: "在线用户", value: "\(serverObs.usersCount)")
                    kvStaticRow(key: "活跃流", value: "\(serverObs.flowsCount)")
                } else if let err = snapshot.errorMessage, snapshot.status == nil {
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                } else {
                    if let status = snapshot.status, !status.version.isEmpty {
                        kvStaticRow(key: "核心版本", value: status.version)
                    }
                    kvStaticRow(key: "活跃连接", value: "\(snapshot.activeConnectionsCount) 条")
                    if let status = snapshot.status, !status.primarySelectedOutbound.isEmpty {
                        kvStaticRow(key: "当前出口", value: status.primarySelectedOutbound)
                    }
                    if let selector = snapshot.groups.first(where: { $0.type == "selector" && !$0.all.isEmpty }) {
                        remoteGroupSwitcher(nodeName: node.name, group: selector, isSwitching: isSwitching)
                    }
                }
            } else {
                Text("点击右上角刷新拉取远端运行状态、活跃连接与出口策略")
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
        }
    }

    func remoteGroupSwitcher(nodeName: String, group: GroupSnapshotInfo, isSwitching: Bool) -> some View {
        HStack(spacing: 6) {
            Text(group.tag)
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .lineLimit(1)
            Spacer()
            Menu {
                ForEach(group.all, id: \.self) { member in
                    Button {
                        Task {
                            await appState.switchMeshRemoteOutbound(
                                nodeName: nodeName,
                                group: group.tag,
                                target: member
                            )
                        }
                    } label: {
                        if member == group.now {
                            Label(member, systemImage: "checkmark")
                        } else {
                            Text(member)
                        }
                    }
                }
            } label: {
                Text(isSwitching ? "切换中…" : group.now)
                    .font(.system(size: 11, weight: .medium))
            }
            .menuStyle(.borderedButton)
            .controlSize(.mini)
            .disabled(isSwitching)
        }
    }

    func kvStaticRow(key: String, value: String) -> some View {
        HStack(spacing: 6) {
            Text(key)
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            Spacer()
            Text(value)
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
        }
    }
}
