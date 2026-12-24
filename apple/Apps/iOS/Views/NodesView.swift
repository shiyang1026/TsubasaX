import OroDesignSystem
import OroShared
import SwiftUI

struct NodesView: View {
    enum ActiveSheet: Identifiable {
        case addSubscription
        case importURI
        case addManualNode
        case qrScanner
        case addCustomGroup
        case editCustomGroup(CustomGroupConfig)
        case inspectNode(TsubasaNode)
        case editSubscription(SubscriptionSource)

        var id: String {
            switch self {
            case .addSubscription: "addSubscription"
            case .importURI: "importURI"
            case .addManualNode: "addManualNode"
            case .qrScanner: "qrScanner"
            case .addCustomGroup: "addCustomGroup"
            case let .editCustomGroup(grp): "editGroup-\(grp.id)"
            case let .inspectNode(node): "node-\(node.id)"
            case let .editSubscription(sub): "sub-\(sub.id)"
            }
        }
    }

    @Environment(AppState.self) private var appState
    @State private var searchText = ""
    @State private var sortOrder: NodeSortOrder = .defaultOrder
    @State private var filterMode: NodeFilterMode = .all
    @State private var collapsedSubscriptionIDs: Set<UUID> = []
    @State private var activeSheet: ActiveSheet?
    @State private var nodePendingDeletion: TsubasaNode?
    @State private var subscriptionPendingDeletion: SubscriptionSource?
    @State private var groupPendingDeletion: CustomGroupConfig?
    @State private var refreshSuccessCounter = 0

    var body: some View {
        let subscriptionNames = Dictionary(
            uniqueKeysWithValues: appState.config.subscriptions.map { ($0.id, $0.name) }
        )
        let visibleNodes = NodeQueryPlanner.filterAndSort(
            nodes: appState.config.nodes,
            searchText: searchText,
            filter: filterMode,
            sort: sortOrder,
            delays: appState.telemetry.nodeDelays,
            subscriptionNames: subscriptionNames
        )
        let isSearching = !searchText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        let groupedNodes = Dictionary(grouping: visibleNodes, by: \.subscriptionID)
        let manualNodes = groupedNodes[nil] ?? []

        NavigationStack {
            List {
                policyGroupsSection
                subscriptionsSections(
                    groupedNodes: groupedNodes,
                    isSearching: isSearching,
                    isFiltered: isSearching || filterMode != .all
                )
                manualNodesSection(manualNodes: manualNodes, totalVisible: visibleNodes.count)
            }
            .listStyle(.insetGrouped)
            .navigationTitle("节点")
            .searchable(text: $searchText, prompt: "搜索节点名、服务器或订阅")
            .toolbar { toolbarContent }
            .refreshable {
                let ok = await appState.refreshAllSubscriptions()
                await appState.refreshGroups()
                if ok {
                    refreshSuccessCounter += 1
                }
            }
            .sensoryFeedback(.success, trigger: refreshSuccessCounter)
            .sheet(
                item: $activeSheet,
                onDismiss: { appState.presentPendingVPNAuthorizationIfNeeded() },
                content: { sheet in
                    sheetContent(for: sheet)
                }
            )
            .confirmationDialog(
                "确认删除节点？",
                isPresented: deletionBinding($nodePendingDeletion),
                titleVisibility: .visible,
                presenting: nodePendingDeletion
            ) { node in
                Button("删除“\(node.name)”", role: .destructive) {
                    appState.deleteNode(id: node.id)
                    nodePendingDeletion = nil
                }
                Button("取消", role: .cancel) { nodePendingDeletion = nil }
            } message: { node in
                Text("删除节点“\(node.name)”后将同时移除其保存的凭据。")
            }
            .confirmationDialog(
                "确认删除订阅？",
                isPresented: deletionBinding($subscriptionPendingDeletion),
                titleVisibility: .visible,
                presenting: subscriptionPendingDeletion
            ) { sub in
                Button("删除订阅及下属节点", role: .destructive) {
                    appState.deleteSubscription(id: sub.id)
                    subscriptionPendingDeletion = nil
                }
                Button("取消", role: .cancel) { subscriptionPendingDeletion = nil }
            } message: { sub in
                Text("将移除订阅“\(sub.name)”及其托管的 \(sub.nodeCount) 个节点。")
            }
            .confirmationDialog(
                "确认删除自定义策略组？",
                isPresented: deletionBinding($groupPendingDeletion),
                titleVisibility: .visible,
                presenting: groupPendingDeletion
            ) { grp in
                Button("删除“\(grp.tag)”", role: .destructive) {
                    appState.deleteCustomGroup(id: grp.id)
                    groupPendingDeletion = nil
                }
                Button("取消", role: .cancel) { groupPendingDeletion = nil }
            }
        }
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if appState.config.hasActiveNodes {
                Button {
                    Task { await appState.testGroupDelay(groupTag: OroConstants.groupDefault) }
                } label: {
                    Image(systemName: "speedometer")
                }
                .disabled(!appState.isTunnelActive)
                .accessibilityLabel(appState.isTunnelActive ? "测速全部节点" : "连接代理后可测速")
            }

            Menu {
                Section("排序方式") {
                    ForEach(NodeSortOrder.allCases) { order in
                        Button {
                            sortOrder = order
                        } label: {
                            if sortOrder == order {
                                Label(order.displayTitle, systemImage: "checkmark")
                            } else {
                                Text(order.displayTitle)
                            }
                        }
                    }
                }
                Section("筛选条件") {
                    ForEach(NodeFilterMode.allCases) { mode in
                        Button {
                            filterMode = mode
                        } label: {
                            if filterMode == mode {
                                Label(mode.displayTitle, systemImage: "checkmark")
                            } else {
                                Text(mode.displayTitle)
                            }
                        }
                    }
                }
            } label: {
                Image(systemName: "line.3.horizontal.decrease.circle")
            }
            .accessibilityLabel("排序与筛选节点")

            Menu {
                Button("扫描二维码导入", systemImage: "qrcode.viewfinder") {
                    activeSheet = .qrScanner
                }
                Button("添加订阅链接", systemImage: "icloud.and.arrow.down") {
                    activeSheet = .addSubscription
                }
                Button("粘贴链接或批量导入", systemImage: "link") {
                    activeSheet = .importURI
                }
                Button("手动填写节点", systemImage: "plus.circle") {
                    activeSheet = .addManualNode
                }
                Divider()
                Button("新建自定义策略组", systemImage: "square.stack.3d.up") {
                    activeSheet = .addCustomGroup
                }
                .disabled(!appState.config.hasActiveNodes)
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("添加订阅、节点或策略组")
        }
    }

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .addSubscription:
            AddSubscriptionSheet().environment(appState)
        case .importURI:
            ImportURISheet().environment(appState)
        case .addManualNode:
            AddManualNodeSheet().environment(appState)
        case .qrScanner:
            QRScannerSheet { payload in
                Task { await appState.importScannedPayload(payload) }
            }
        case .addCustomGroup:
            CustomGroupEditorSheet(existing: nil).environment(appState)
        case let .editCustomGroup(grp):
            CustomGroupEditorSheet(existing: grp).environment(appState)
        case let .inspectNode(node):
            NodeDetailSheet(node: node).environment(appState)
        case let .editSubscription(sub):
            SubscriptionEditSheet(subscription: sub).environment(appState)
        }
    }

    private func deletionBinding(_ storage: Binding<(some Any)?>) -> Binding<Bool> {
        Binding(
            get: { storage.wrappedValue != nil },
            set: { presented in
                if !presented {
                    storage.wrappedValue = nil
                }
            }
        )
    }
}

extension NodesView {
    private var policyGroupsSection: some View {
        Section {
            let displayGroups = effectiveGroups
            if displayGroups.isEmpty {
                Text("导入节点后将自动生成默认出口、AI 专线、国内直连与故障转移策略组。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(displayGroups) { group in
                    let custom = appState.config.customGroups.first(where: { $0.tag == group.tag })
                    NavigationLink {
                        PolicyGroupDetailView(group: group)
                    } label: {
                        PolicyGroupRowView(group: group, isCustom: custom != nil)
                    }
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        if let custom {
                            Button("删除", role: .destructive) {
                                groupPendingDeletion = custom
                            }
                            Button("编辑") {
                                activeSheet = .editCustomGroup(custom)
                            }
                            .tint(.accentColor)
                        }
                    }
                    .contextMenu {
                        if let custom {
                            Button("编辑策略组", systemImage: "slider.horizontal.3") {
                                activeSheet = .editCustomGroup(custom)
                            }
                            Button("删除策略组", systemImage: "trash", role: .destructive) {
                                groupPendingDeletion = custom
                            }
                        }
                    }
                }
            }
        } header: {
            Text("策略组")
        } footer: {
            if !appState.isTunnelActive, appState.config.hasActiveNodes {
                Text("连接代理后可使用测速与实时切换功能；左滑自定义策略组可编辑或删除。")
            }
        }
    }

    @ViewBuilder
    private func subscriptionsSections(
        groupedNodes: [UUID?: [TsubasaNode]],
        isSearching: Bool,
        isFiltered: Bool
    ) -> some View {
        if appState.config.subscriptions.isEmpty {
            if !isFiltered {
                Section("订阅链接") {
                    Button {
                        activeSheet = .addSubscription
                    } label: {
                        Label("添加订阅链接", systemImage: "icloud.and.arrow.down")
                    }
                }
            }
        } else {
            let displaySubscriptions = isFiltered
                ? appState.config.subscriptions.filter { !(groupedNodes[$0.id] ?? []).isEmpty }
                : appState.config.subscriptions

            if !displaySubscriptions.isEmpty {
                Section {
                    ForEach(displaySubscriptions) { sub in
                        let subNodes = groupedNodes[sub.id] ?? []
                        let isCollapsed = isSearching ? false : collapsedSubscriptionIDs.contains(sub.id)
                        SubscriptionHeaderRow(
                            sub: sub,
                            visibleCount: subNodes.count,
                            isCollapsed: isCollapsed,
                            onToggleCollapse: {
                                if collapsedSubscriptionIDs.contains(sub.id) {
                                    collapsedSubscriptionIDs.remove(sub.id)
                                } else {
                                    collapsedSubscriptionIDs.insert(sub.id)
                                }
                            },
                            onEdit: { activeSheet = .editSubscription(sub) },
                            onRequestDelete: { subscriptionPendingDeletion = sub }
                        )
                        if !isCollapsed {
                            ForEach(subNodes) { node in
                                NodePoolRowView(
                                    node: node,
                                    onInspect: { activeSheet = .inspectNode(node) },
                                    onRequestDelete: { nodePendingDeletion = node }
                                )
                            }
                        }
                    }
                } header: {
                    HStack {
                        Text("订阅与节点")
                        Spacer()
                        Button(appState.isUpdatingSubscriptions ? "刷新中…" : "全部刷新") {
                            Task { await appState.refreshAllSubscriptions() }
                        }
                        .font(.caption)
                        .disabled(appState.isUpdatingSubscriptions)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func manualNodesSection(manualNodes: [TsubasaNode], totalVisible: Int) -> some View {
        let hasAnyNodes = !appState.config.nodes.isEmpty
        if !hasAnyNodes {
            Section("节点列表") {
                ContentUnavailableView(
                    "暂无节点",
                    systemImage: "server.rack",
                    description: Text("点击右上角 + 扫描二维码、添加订阅或粘贴节点链接")
                )
            }
        } else if totalVisible == 0 {
            Section("搜索结果") {
                ContentUnavailableView(
                    "未找到匹配节点",
                    systemImage: "magnifyingglass",
                    description: Text("请调整搜索关键词或筛选条件")
                )
            }
        } else if !manualNodes.isEmpty {
            Section("手动节点（\(manualNodes.count)）") {
                ForEach(manualNodes) { node in
                    NodePoolRowView(
                        node: node,
                        onInspect: { activeSheet = .inspectNode(node) },
                        onRequestDelete: { nodePendingDeletion = node }
                    )
                }
            }
        }
    }

    private var effectiveGroups: [GroupSnapshotInfo] {
        if !appState.telemetry.groups.isEmpty {
            return appState.telemetry.groups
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
                    displayType: OutboundDisplayName.groupTypeTitle(for: grp.groupType.rawValue),
                    now: nowMember,
                    all: grp.outbounds
                )
            )
        }
        return built
    }
}
