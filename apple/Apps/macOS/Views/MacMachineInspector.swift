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

    var body: some View {
        if let node {
            ScrollView {
                VStack(alignment: .leading, spacing: 14) {
                    header(node)
                    addressSection(node)
                    if node.id != instance.selfID, node.isExitCapable {
                        exitActionSection(node)
                    }
                    if node.id != instance.selfID {
                        remoteViewSection(node)
                    }
                    servicesSection(node)
                    if !node.behind.isEmpty {
                        subnetsSection(node)
                    }
                    managementActions(node)
                }
                .padding(14)
            }
        } else {
            VStack(spacing: 8) {
                Spacer()
                Text("未选择设备")
                    .font(.system(size: 12.5, weight: .medium))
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
        return VStack(alignment: .leading, spacing: 4) {
            Text(node.displayTitle(language: lang))
                .font(.system(size: 13.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
            Text("\(instance.pathSummary(for: node, language: lang)) · \(instance.roleSummary(for: node))")
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
        }
    }

    private func addressSection(_ node: MeshNodeView) -> some View {
        let lang = appState.config.settings.language
        let presence = instance.presenceState(for: node)
        return VStack(alignment: .leading, spacing: 6) {
            if node.hasSyncedName {
                kvRow(key: "内网域名", value: node.internalHostname) {
                    appState.copyText(node.internalHostname, toastMessage: "已复制 \(node.internalHostname)")
                }
            } else {
                kvStaticRow(key: "内网域名", value: node.displayTitle(language: lang))
            }
            if !node.inside.isEmpty {
                kvRow(key: "内网 IP", value: node.inside) {
                    appState.copyText(node.inside, toastMessage: "已复制 \(node.inside)")
                }
            } else {
                kvStaticRow(key: "内网 IP", value: node.displayAddressSubtitle(presence: presence, language: lang))
            }
        }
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
        return VStack(alignment: .leading, spacing: 6) {
            HStack {
                sectionTitle(isSelf ? AppStrings.text(.meshLocalServicesTitle, language: lang) : "远端服务端口")
                Spacer()
                if !isSelf || appState.config.settings.mesh.exposeLocalPorts {
                    Button(isLoading ? "扫描中…" : "刷新") {
                        Task { await appState.loadMeshNodeThings(nodeName: node.name) }
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.brand(scheme))
                    .disabled(isLoading)
                }
            }
            if isSelf, !appState.config.settings.mesh.exposeLocalPorts {
                Text("当前未开启本机服务共享；开启后网内其他设备可访问本机非回环端口。")
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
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
                }
                if things.isEmpty {
                    Text(isSelf ? "暂未检测到对外监听的非回环端口" : "点击刷新获取该设备当前对外可见的服务端口")
                        .font(.system(size: 11))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                } else {
                    ForEach(things) { thing in
                        let endpoint = isSelf
                            ? node.httpServiceURL(port: thing.port)
                            : "\(node.internalHostname):\(thing.port)"
                        HStack {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(thing.displayName)
                                    .font(.system(size: 12, weight: .medium))
                                    .foregroundStyle(MacPalette.primaryText(scheme))
                                    .lineLimit(1)
                                Text(isSelf ? endpoint : ":\(thing.port)")
                                    .font(.system(size: 11, design: .monospaced))
                                    .foregroundStyle(MacPalette.secondaryText(scheme))
                                    .lineLimit(1)
                            }
                            Spacer()
                            Button("复制") {
                                appState.copyText(endpoint, toastMessage: "已复制 \(endpoint)")
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.mini)
                        }
                    }
                }
            }
        }
        .task(id: "\(node.id)-\(appState.config.settings.mesh.exposeLocalPorts)") {
            if isSelf, appState.config.settings.mesh.exposeLocalPorts, !node.name.isEmpty {
                await appState.loadMeshNodeThings(nodeName: node.name, silent: true)
            }
        }
    }

    func subnetsSection(_ node: MeshNodeView) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            sectionTitle("后方局域网网段")
            ForEach(node.behind, id: \.self) { cidr in
                Text(cidr)
                    .font(.system(size: 11.5, design: .monospaced))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
            }
        }
    }

    func managementActions(_ node: MeshNodeView) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            sectionTitle("操作与管理")
            Button("临时分享此设备（24 小时）") {
                onShare(node)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            Button("编辑名称、权限与子网") {
                onEdit(node)
            }
            .buttonStyle(.bordered)
            .controlSize(.small)

            if node.id != instance.selfID {
                Button("吊销此设备权限", role: .destructive) {
                    onRevoke(node)
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
        }
    }

    func sectionTitle(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 11, weight: .semibold))
            .foregroundStyle(MacPalette.secondaryText(scheme))
    }

    func kvRow(key: String, value: String, onCopy: @escaping () -> Void) -> some View {
        HStack(spacing: 6) {
            Text(key)
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            Spacer()
            Text(value)
                .font(.system(size: 11.5, design: .monospaced))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
            Button(action: onCopy) {
                Image(systemName: "doc.on.doc")
                    .font(.system(size: 10.5))
            }
            .buttonStyle(.plain)
            .foregroundStyle(MacPalette.secondaryText(scheme))
            .help("复制")
        }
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
                Button(isLoading ? "查询中…" : "刷新") {
                    Task { await appState.loadMeshRemoteOverview(nodeName: node.name) }
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.brand(scheme))
                .disabled(isLoading || isSwitching)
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
                Text("按需拉取远端运行状态、活跃连接与出口策略")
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
