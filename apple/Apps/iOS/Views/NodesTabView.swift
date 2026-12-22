import OroDesignSystem
import OroShared
import SwiftUI

struct NodesTabView: View {
    @Environment(AppState.self) private var appState

    @State private var showAddSubscription = false
    @State private var showImportURI = false
    @State private var showAddManualNode = false
    @State private var showQRScanner = false
    @State private var showAddCustomGroup = false
    @State private var editingCustomGroup: CustomGroupConfig?
    @State private var inspectingNode: TsubasaNode?
    @State private var editingSubscription: SubscriptionSource?
    @State private var refreshSuccessCounter = 0

    var body: some View {
        NavigationStack {
            List {
                subscriptionsSection
                policyGroupsSection
                if !appState.config.customGroups.isEmpty {
                    customGroupsSection
                }
                nodesPoolSection
            }
            .listStyle(.insetGrouped)
            .navigationTitle("节点")
            .toolbar {
                ToolbarItemGroup(placement: .topBarTrailing) {
                    if appState.isTunnelActive {
                        Button {
                            Task { await appState.testGroupDelay(groupTag: OroConstants.groupDefault) }
                        } label: {
                            Image(systemName: "speedometer")
                        }
                        .accessibilityLabel("测速全部节点")
                    }

                    Menu {
                        Button("扫描二维码导入", systemImage: "qrcode.viewfinder") {
                            showQRScanner = true
                        }
                        Button("导入远端订阅 URL", systemImage: "icloud.and.arrow.down") {
                            showAddSubscription = true
                        }
                        Button("粘贴链接或批量导入", systemImage: "link") {
                            showImportURI = true
                        }
                        Button("手动添加节点", systemImage: "plus.circle") {
                            showAddManualNode = true
                        }
                        Divider()
                        Button("新建自定义策略组", systemImage: "square.stack.3d.up") {
                            showAddCustomGroup = true
                        }
                        .disabled(!appState.config.hasActiveNodes)
                    } label: {
                        Image(systemName: "plus")
                    }
                    .accessibilityLabel("添加订阅、节点或策略组")
                }
            }
            .refreshable {
                let subOK = await appState.refreshAllSubscriptions()
                await appState.refreshGroups()
                if subOK {
                    refreshSuccessCounter += 1
                }
            }
            .sensoryFeedback(.success, trigger: refreshSuccessCounter)
            .sheet(isPresented: $showAddSubscription) {
                AddSubscriptionSheet().environment(appState)
            }
            .sheet(isPresented: $showImportURI) {
                ImportURISheet().environment(appState)
            }
            .sheet(isPresented: $showAddManualNode) {
                AddManualNodeSheet().environment(appState)
            }
            .sheet(isPresented: $showQRScanner) {
                QRScannerSheet { payload in
                    Task { await appState.importScannedPayload(payload) }
                }
            }
            .sheet(isPresented: $showAddCustomGroup) {
                CustomGroupEditorSheet(existing: nil).environment(appState)
            }
            .sheet(item: $editingCustomGroup) { grp in
                CustomGroupEditorSheet(existing: grp).environment(appState)
            }
            .sheet(item: $inspectingNode) { node in
                NodeDetailSheet(node: node).environment(appState)
            }
            .sheet(item: $editingSubscription) { sub in
                SubscriptionEditSheet(subscription: sub).environment(appState)
            }
        }
    }
}

extension NodesTabView {
    private var subscriptionsSection: some View {
        Section {
            if appState.config.subscriptions.isEmpty {
                Button {
                    showAddSubscription = true
                } label: {
                    Label("添加 oro-control 远端订阅", systemImage: "icloud.and.arrow.down")
                }
            } else {
                ForEach(appState.config.subscriptions) { sub in
                    SubscriptionRowView(sub: sub) {
                        editingSubscription = sub
                    }
                }
                .onDelete { offsets in
                    let ids = offsets.map { appState.config.subscriptions[$0].id }
                    for id in ids {
                        appState.deleteSubscription(id: id)
                    }
                }
            }
        } header: {
            HStack {
                Text("远端订阅")
                Spacer()
                if !appState.config.subscriptions.isEmpty {
                    Button(appState.isUpdatingSubscriptions ? "刷新中…" : "全部刷新") {
                        Task { await appState.refreshAllSubscriptions() }
                    }
                    .font(.caption)
                    .disabled(appState.isUpdatingSubscriptions)
                }
            }
        }
    }

    private var customGroupsSection: some View {
        Section("自定义策略组（\(appState.config.customGroups.count)）") {
            ForEach(appState.config.customGroups) { grp in
                Button {
                    editingCustomGroup = grp
                } label: {
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(grp.tag)
                                .font(.subheadline.weight(.medium))
                                .foregroundStyle(.primary)
                            Text("\(grp.groupType.rawValue.uppercased()) · \(grp.outbounds.count) 个成员")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Image(systemName: "slider.horizontal.3")
                            .font(.caption)
                            .foregroundStyle(.tertiary)
                    }
                }
            }
            .onDelete { offsets in
                let ids = offsets.map { appState.config.customGroups[$0].id }
                for id in ids {
                    appState.deleteCustomGroup(id: id)
                }
            }
        }
    }

    private var policyGroupsSection: some View {
        Section("策略组") {
            let displayGroups = effectiveGroups
            if displayGroups.isEmpty {
                Text("导入节点后将自动生成默认出口、AI 专线、国内直连与故障转移策略组")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(displayGroups) { group in
                    NavigationLink {
                        PolicyGroupDetailView(group: group)
                    } label: {
                        PolicyGroupRowView(group: group)
                    }
                }
            }
        }
    }

    private var nodesPoolSection: some View {
        Section("全部节点（\(appState.config.nodes.count)）") {
            if appState.config.nodes.isEmpty {
                ContentUnavailableView(
                    "暂无节点",
                    systemImage: "server.rack",
                    description: Text("点击右上角 + 导入订阅或粘贴 tsubasa:// 链接")
                )
            } else {
                ForEach(appState.config.nodes) { node in
                    NodePoolRowView(node: node) {
                        inspectingNode = node
                    }
                }
            }
        }
    }

    private var effectiveGroups: [GroupSnapshotInfo] {
        if !appState.groups.isEmpty {
            return appState.groups
        }
        guard appState.config.hasActiveNodes else { return [] }
        let names = appState.config.activeNodes.map(\.name)
        var built: [GroupSnapshotInfo] = [
            GroupSnapshotInfo(
                tag: OroConstants.groupDefault,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[OroConstants.groupDefault] ?? OroConstants.groupAuto,
                all: [OroConstants.groupAuto, OroConstants.groupFallback] + names + [OroConstants.outboundDirect]
            ),
            GroupSnapshotInfo(
                tag: OroConstants.groupAI,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[OroConstants.groupAI] ?? OroConstants.groupDefault,
                all: [OroConstants.groupDefault, OroConstants.groupAuto, OroConstants.groupFallback] + names
            ),
            GroupSnapshotInfo(
                tag: OroConstants.groupDirectCN,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[OroConstants.groupDirectCN] ?? OroConstants.outboundDirect,
                all: [OroConstants.outboundDirect, OroConstants.groupDefault]
            ),
        ]
        for grp in appState.config.customGroups {
            let nowMember = appState.config.selectedMembers[grp.tag]
                ?? grp.defaultMember
                ?? grp.outbounds.first
                ?? ""
            built.append(
                GroupSnapshotInfo(
                    tag: grp.tag,
                    type: grp.groupType.rawValue,
                    displayType: grp.groupType.rawValue.uppercased(),
                    now: nowMember,
                    all: grp.outbounds
                )
            )
        }
        return built
    }
}

private struct SubscriptionRowView: View {
    @Environment(AppState.self) private var appState
    let sub: SubscriptionSource
    let onEdit: @MainActor () -> Void

    var body: some View {
        let isRefreshing = appState.refreshingSubscriptionIDs.contains(sub.id)
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(sub.name)
                    .font(.subheadline.weight(.semibold))
                if !sub.enabled {
                    OroCapabilityBadge("已暂停")
                }
                Spacer()
                Text("\(sub.nodeCount) 个节点")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            Text(OroLogging.redactText(sub.url))
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            HStack {
                if let updated = sub.lastUpdatedAt {
                    Text("更新于 \(updated.formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Button("刷新") {
                        Task { try? await appState.refreshSubscription(id: sub.id) }
                    }
                    .font(.caption)
                    .buttonStyle(.borderless)
                }
            }
            if let err = sub.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(.red)
            }
        }
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { onEdit() }
    }
}

private struct PolicyGroupRowView: View {
    let group: GroupSnapshotInfo

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text(group.tag)
                    .font(.subheadline.weight(.medium))
                Text(group.displayType)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(group.now)
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

private struct NodePoolRowView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let node: TsubasaNode
    let onInspect: @MainActor () -> Void

    var body: some View {
        let delay = appState.nodeDelays[node.name]
        let testing = appState.testingNodeTags.contains(node.name)

        HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    Text(node.name)
                        .font(.subheadline.weight(.medium))
                        .lineLimit(1)
                    if !node.enabled {
                        OroCapabilityBadge("已停用")
                    }
                }
                Text(node.server)
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                HStack(spacing: 5) {
                    OroCapabilityBadge(
                        node.transport.uppercased(),
                        tint: OroPalette.uploadChart(for: colorScheme)
                    )
                    if node.obfs {
                        OroCapabilityBadge("OBFS", tint: OroPalette.accent(for: colorScheme))
                    }
                    if !node.look.isEmpty {
                        OroCapabilityBadge("LOOK:\(node.look.uppercased())")
                    }
                    if !node.pin.isEmpty {
                        OroCapabilityBadge("PIN")
                    }
                    if !node.derivedViaPSK.isEmpty {
                        OroCapabilityBadge("VIA")
                    }
                }
            }
            Spacer(minLength: 6)
            if appState.isTunnelActive, node.enabled {
                Button {
                    Task { await appState.testNodeDelay(tag: node.name) }
                } label: {
                    LatencyBadgeView(delayMS: delay, isTesting: testing)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("测试 \(node.name) 延迟")
            }
        }
        .opacity(node.enabled ? 1.0 : 0.52)
        .padding(.vertical, 2)
        .contentShape(Rectangle())
        .onTapGesture { onInspect() }
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            if appState.isTunnelActive, node.enabled {
                Button("测速") {
                    Task { await appState.testNodeDelay(tag: node.name) }
                }
                .tint(OroPalette.uploadChart(for: colorScheme))
            }
            Button(node.enabled ? "停用" : "启用") {
                appState.toggleNodeEnabled(id: node.id)
            }
            .tint(.orange)
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: true) {
            Button("删除", role: .destructive) {
                appState.deleteNode(id: node.id)
            }
        }
    }
}

private struct PolicyGroupDetailView: View {
    @Environment(AppState.self) private var appState
    let group: GroupSnapshotInfo

    var body: some View {
        let liveGroup = appState.groups.first(where: { $0.tag == group.tag }) ?? group
        let selectedMember = appState.groups.first(where: { $0.tag == group.tag })?.now
            ?? appState.config.selectedMembers[liveGroup.tag]
            ?? liveGroup.now
        let canSelect = liveGroup.type == "selector"

        List {
            ForEach(liveGroup.all, id: \.self) { member in
                PolicyGroupMemberRow(
                    groupTag: liveGroup.tag,
                    member: member,
                    isSelected: member == selectedMember,
                    canSelect: canSelect
                )
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(liveGroup.tag)
        .sensoryFeedback(.selection, trigger: selectedMember)
        .toolbar {
            if appState.isTunnelActive {
                ToolbarItem(placement: .topBarTrailing) {
                    Button("测速") {
                        Task { await appState.testGroupDelay(groupTag: liveGroup.tag) }
                    }
                }
            }
        }
    }
}

private struct PolicyGroupMemberRow: View {
    @Environment(AppState.self) private var appState
    let groupTag: String
    let member: String
    let isSelected: Bool
    let canSelect: Bool

    var body: some View {
        let isTesting = appState.testingNodeTags.contains(member)
        let delay = appState.nodeDelays[member]

        Button {
            guard canSelect else { return }
            Task { await appState.selectOutbound(group: groupTag, outbound: member) }
        } label: {
            HStack {
                Text(member)
                    .font(.subheadline.weight(isSelected ? .semibold : .regular))
                    .foregroundStyle(.primary)
                Spacer()
                if isTesting || delay != nil {
                    LatencyBadgeView(delayMS: delay, isTesting: isTesting)
                }
                if isSelected {
                    Image(systemName: "checkmark")
                        .foregroundStyle(Color.accentColor)
                        .fontWeight(.semibold)
                }
            }
        }
        .disabled(!canSelect)
    }
}
