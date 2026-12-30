import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

private enum NodesTabMode: String, CaseIterable, Identifiable {
    case policies = "策略组"
    case nodes = "节点"

    var id: String {
        rawValue
    }
}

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
    @Environment(\.colorScheme) private var colorScheme
    @State private var tabMode: NodesTabMode = .policies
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
        NavigationStack {
            Group {
                if tabMode == .policies {
                    policiesCanvas
                } else {
                    nodesListCanvas
                }
            }
            .navigationTitle(tabMode == .policies ? "策略" : "节点")
            .toolbar { toolbarContent }
            .navigationDestination(for: String.self) { groupTag in
                if let target = effectiveGroups.first(where: { $0.tag == groupTag }) {
                    PolicyGroupDetailView(group: target)
                } else {
                    ContentUnavailableView("策略组不可用", systemImage: "square.stack.3d.up")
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
                "删除节点？",
                isPresented: deletionBinding($nodePendingDeletion),
                titleVisibility: .visible,
                presenting: nodePendingDeletion
            ) { node in
                Button("删除“\(node.name)”", role: .destructive) {
                    appState.deleteNode(id: node.id)
                    nodePendingDeletion = nil
                }
                Button("取消", role: .cancel) { nodePendingDeletion = nil }
            }
            .confirmationDialog(
                "删除订阅？",
                isPresented: deletionBinding($subscriptionPendingDeletion),
                titleVisibility: .visible,
                presenting: subscriptionPendingDeletion
            ) { sub in
                Button("删除“\(sub.name)”", role: .destructive) {
                    appState.deleteSubscription(id: sub.id)
                    subscriptionPendingDeletion = nil
                }
                Button("取消", role: .cancel) { subscriptionPendingDeletion = nil }
            }
            .confirmationDialog(
                "删除策略组？",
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
}

extension NodesView {
    private var policiesCanvas: some View {
        let displayGroups = effectiveGroups

        return ScrollView {
            VStack(spacing: 14) {
                modeSwitchBar

                if displayGroups.isEmpty {
                    ContentUnavailableView {
                        Label("暂无策略组", systemImage: "square.stack.3d.up")
                    } description: {
                        Text("导入订阅或节点后将自动生成分流策略组")
                    } actions: {
                        Button {
                            activeSheet = .addSubscription
                        } label: {
                            Label("添加订阅链接", systemImage: "icloud.and.arrow.down.fill")
                                .font(.subheadline.weight(.semibold))
                                .padding(.horizontal, 18)
                                .padding(.vertical, 10)
                        }
                        .tsubasaxGlassButtonStyle(
                            .prominent,
                            tint: TsubasaXPalette.prominentBrandFill(for: colorScheme)
                        )
                    }
                    .padding(.top, 48)
                } else {
                    TsubasaXSectionHeader(
                        "出站策略组",
                        count: displayGroups.count,
                        actionSymbol: "speedometer",
                        actionAccessibilityLabel: "测试默认组延迟",
                        isDisabled: appState.isTransitioning || !appState.config.hasActiveNodes
                    ) {
                        Task { await appState.testGroupDelay(groupTag: TsubasaXConstants.groupDefault) }
                    }

                    VStack(spacing: 12) {
                        ForEach(displayGroups) { group in
                            let custom = appState.config.customGroups.first(where: { $0.tag == group.tag })
                            NavigationLink(value: group.tag) {
                                PolicyGroupSummaryCard(
                                    tag: group.tag,
                                    groupType: group.type,
                                    chainText: chainLabel(for: group),
                                    typeLabel: OutboundDisplayName.groupTypeTitle(for: group.type),
                                    delayMS: resolvedDelay(for: group),
                                    isCustom: custom != nil
                                )
                                .contentShape(
                                    .contextMenuPreview,
                                    RoundedRectangle(cornerRadius: TsubasaXRadius.card, style: .continuous)
                                )
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                if appState.config.hasActiveNodes, !appState.isTransitioning {
                                    Button("测速该组", systemImage: "speedometer") {
                                        Task { await appState.testGroupDelay(groupTag: group.tag) }
                                    }
                                }
                                if let custom {
                                    Button("编辑策略组", systemImage: "slider.horizontal.3") {
                                        activeSheet = .editCustomGroup(custom)
                                    }
                                    Button("删除策略组", systemImage: "trash", role: .destructive) {
                                        groupPendingDeletion = custom
                                    }
                                }
                            }
                            .geometryGroup()
                        }
                    }
                    .transaction { transaction in
                        transaction.animation = nil
                    }
                }
            }
            .padding(.horizontal, TsubasaXSpacing.lg)
            .padding(.top, TsubasaXSpacing.xs)
            .tsubasaxReadableWidth(TsubasaXLayout.compactReadableMaxWidth)
        }
        .contentMargins(.bottom, 28, for: .scrollContent)
        .background(TsubasaXPalette.canvasBackground(for: colorScheme))
        .refreshable {
            let ok = await appState.refreshAllSubscriptions()
            await appState.refreshGroups()
            if ok {
                refreshSuccessCounter += 1
            }
        }
    }

    private var nodesListCanvas: some View {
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

        return List {
            Section {
                modeSwitchBar
                    .listRowBackground(Color.clear)
                    .listRowInsets(EdgeInsets(top: 2, leading: 0, bottom: 2, trailing: 0))
            }

            subscriptionsSections(
                groupedNodes: groupedNodes,
                isSearching: isSearching,
                isFiltered: isSearching || filterMode != .all
            )
            manualNodesSection(manualNodes: manualNodes, totalVisible: visibleNodes.count)
        }
        .listStyle(.insetGrouped)
        .contentMargins(.bottom, 28, for: .scrollContent)
        .searchable(text: $searchText, prompt: "搜索节点或订阅")
        .refreshable {
            let ok = await appState.refreshAllSubscriptions()
            await appState.refreshGroups()
            if ok {
                refreshSuccessCounter += 1
            }
        }
    }

    private var modeSwitchBar: some View {
        Picker("视图", selection: $tabMode) {
            ForEach(NodesTabMode.allCases) { mode in
                Text(mode.rawValue).tag(mode)
            }
        }
        .pickerStyle(.segmented)
    }

    @ToolbarContentBuilder
    private var toolbarContent: some ToolbarContent {
        ToolbarItemGroup(placement: .topBarTrailing) {
            if appState.config.hasActiveNodes {
                Button {
                    Task { await appState.testGroupDelay(groupTag: TsubasaXConstants.groupDefault) }
                } label: {
                    Image(systemName: "speedometer")
                }
                .disabled(appState.isTransitioning)
                .accessibilityLabel("全部测速")
            }

            if tabMode == .nodes {
                Menu {
                    Section("排序") {
                        ForEach(NodeSortOrder.allCases) { order in
                            Button { sortOrder = order } label: {
                                if sortOrder == order {
                                    Label(order.displayTitle, systemImage: "checkmark")
                                } else {
                                    Text(order.displayTitle)
                                }
                            }
                        }
                    }
                    Section("筛选") {
                        ForEach(NodeFilterMode.allCases) { mode in
                            Button { filterMode = mode } label: {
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
                .accessibilityLabel("排序与筛选")
            }

            Menu {
                Button("扫描二维码", systemImage: "qrcode.viewfinder") { activeSheet = .qrScanner }
                Button("添加订阅链接", systemImage: "icloud.and.arrow.down") { activeSheet = .addSubscription }
                Button("粘贴节点链接", systemImage: "link") { activeSheet = .importURI }
                Button("手动填写节点", systemImage: "plus.circle") { activeSheet = .addManualNode }
                Divider()
                Button("新建策略组", systemImage: "square.stack.3d.up") { activeSheet = .addCustomGroup }
                    .disabled(!appState.config.hasActiveNodes)
            } label: {
                Image(systemName: "plus")
            }
            .accessibilityLabel("添加")
        }
    }

    @ViewBuilder
    private func sheetContent(for sheet: ActiveSheet) -> some View {
        switch sheet {
        case .addSubscription: AddSubscriptionSheet().environment(appState)
        case .importURI: ImportURISheet().environment(appState)
        case .addManualNode: AddManualNodeSheet().environment(appState)
        case .qrScanner:
            QRScannerSheet { payload in
                Task {
                    await appState.importScannedPayload(payload)
                    appState.presentPendingVPNAuthorizationIfNeeded()
                }
            }
        case .addCustomGroup: CustomGroupEditorSheet(existing: nil).environment(appState)
        case let .editCustomGroup(grp): CustomGroupEditorSheet(existing: grp).environment(appState)
        case let .inspectNode(node): NodeDetailSheet(node: node).environment(appState)
        case let .editSubscription(sub): SubscriptionEditSheet(subscription: sub).environment(appState)
        }
    }

    private func deletionBinding(_ storage: Binding<(some Any)?>) -> Binding<Bool> {
        Binding(
            get: { storage.wrappedValue != nil },
            set: { if !$0 { storage.wrappedValue = nil } }
        )
    }

    private func chainLabel(for group: GroupSnapshotInfo) -> String {
        let nowLogical = OutboundDisplayName.logicalTag(for: group.now)
        let nowDisplay = OutboundDisplayName.displayName(for: nowLogical)
        let resolvedLogical = OutboundDisplayName.logicalTag(for: appState.telemetry.resolvedDefaultNode)
        if group.tag == TsubasaXConstants.groupDefault,
           appState.isTunnelActive,
           !resolvedLogical.isEmpty,
           resolvedLogical != nowLogical
        {
            let resolved = OutboundDisplayName.displayName(for: resolvedLogical)
            return "\(nowDisplay) › \(resolved)"
        }
        return nowDisplay
    }

    private func resolvedDelay(for group: GroupSnapshotInfo) -> Int? {
        let resolvedLogical = OutboundDisplayName.logicalTag(for: appState.telemetry.resolvedDefaultNode)
        if group.tag == TsubasaXConstants.groupDefault,
           !resolvedLogical.isEmpty,
           let delay = appState.telemetry.nodeDelays[appState.telemetry.resolvedDefaultNode]
           ?? appState.telemetry.nodeDelays[resolvedLogical]
        {
            return delay
        }
        let nowLogical = OutboundDisplayName.logicalTag(for: group.now)
        return appState.telemetry.nodeDelays[group.now] ?? appState.telemetry.nodeDelays[nowLogical]
    }

    @ViewBuilder
    private func subscriptionsSections(
        groupedNodes: [UUID?: [TsubasaNode]],
        isSearching: Bool,
        isFiltered: Bool
    ) -> some View {
        if !appState.config.subscriptions.isEmpty {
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
                        Text("订阅")
                        Spacer()
                        Button(appState.isUpdatingSubscriptions ? "更新中…" : "全部更新") {
                            Task { await appState.refreshAllSubscriptions() }
                        }
                        .font(.caption.weight(.medium))
                        .disabled(appState.isUpdatingSubscriptions)
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func manualNodesSection(manualNodes: [TsubasaNode], totalVisible: Int) -> some View {
        if appState.config.nodes.isEmpty {
            Section {
                ContentUnavailableView("暂无节点", systemImage: "server.rack")
            }
        } else if totalVisible == 0 {
            Section {
                ContentUnavailableView("无匹配节点", systemImage: "magnifyingglass")
            }
        } else if !manualNodes.isEmpty {
            Section("自建节点（\(manualNodes.count)）") {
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
        if appState.isTunnelActive, !appState.telemetry.groups.isEmpty {
            return appState.telemetry.groups
        }
        guard appState.config.hasActiveNodes else { return [] }
        let names = appState.config.activeNodes.map(\.name)
        let validTags = Set(names)
            .union([TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback, TsubasaXConstants.outboundDirect])
            .union(appState.config.customGroups.map(\.tag))
        let fallbackLead = names.first ?? ""
        var built: [GroupSnapshotInfo] = [
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupAuto,
                type: "urltest",
                displayType: OutboundDisplayName.groupTypeTitle(for: "urltest"),
                now: fallbackLead,
                all: names
            ),
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupFallback,
                type: "fallback",
                displayType: OutboundDisplayName.groupTypeTitle(for: "fallback"),
                now: fallbackLead,
                all: names
            ),
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupDefault,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[TsubasaXConstants.groupDefault] ?? TsubasaXConstants.groupAuto,
                all: [TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback] + names +
                    [TsubasaXConstants.outboundDirect]
            ),
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupAI,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[TsubasaXConstants.groupAI] ?? TsubasaXConstants.groupDefault,
                all: [TsubasaXConstants.groupDefault, TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback] +
                    names
            ),
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupDirectCN,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[TsubasaXConstants.groupDirectCN] ?? TsubasaXConstants
                    .outboundDirect,
                all: [TsubasaXConstants.outboundDirect, TsubasaXConstants.groupDefault]
            ),
        ]
        for grp in appState.config.customGroups {
            let filteredOutbounds = grp.outbounds.filter { $0 != grp.tag && validTags.contains($0) }
            guard !filteredOutbounds.isEmpty else { continue }
            let savedNow = appState.config.selectedMembers[grp.tag]
            let nowMember = (savedNow.flatMap { filteredOutbounds.contains($0) ? $0 : nil })
                ?? (grp.defaultMember.flatMap { filteredOutbounds.contains($0) ? $0 : nil })
                ?? filteredOutbounds.first
                ?? ""
            built.append(
                GroupSnapshotInfo(
                    tag: grp.tag,
                    type: grp.groupType.rawValue,
                    displayType: OutboundDisplayName.groupTypeTitle(for: grp.groupType.rawValue),
                    now: nowMember,
                    all: filteredOutbounds
                )
            )
        }
        return built
    }
}
