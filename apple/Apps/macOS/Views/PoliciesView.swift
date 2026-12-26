import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

private enum PoliciesSegment: String, CaseIterable, Identifiable {
    case groups
    case subscriptions

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .groups: return "策略组"
        case .subscriptions: return "订阅与节点"
        }
    }
}

struct PolicyGroupCardModel: Equatable {
    let tag: String
    let type: String
    let displayType: String
    let now: String
    let members: [String]
    let customGroup: CustomGroupConfig?

    var isSelectable: Bool {
        type.lowercased() == "selector"
    }
}

struct PoliciesView: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState

    @State private var segment: PoliciesSegment = .groups
    @State private var selectedGroupTag = TsubasaXConstants.groupDefault
    @State private var nodeFilterText = ""
    @State private var sortByLatency = false
    @State private var showAddSubscription = false
    @State private var editingSubscription: SubscriptionSource?
    @State private var showImportURI = false
    @State private var editingNode: TsubasaNode?
    @State private var showNewNodeSheet = false
    @State private var qrCodePayload: NodeQRCodePayload?
    @State private var showNewCustomGroup = false
    @State private var editingCustomGroup: CustomGroupConfig?

    private let tileColumns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 3)

    var body: some View {
        MacPageScaffold(title: MacNavigationTab.policies.title) {
            toolbar
        } content: {
            ScrollView {
                Group {
                    switch segment {
                    case .groups:
                        groupsContent
                    case .subscriptions:
                        PoliciesSubscriptionsSection(
                            appState: appState,
                            onAddSubscription: { showAddSubscription = true },
                            onEditSubscription: { editingSubscription = $0 },
                            onNewNode: { showNewNodeSheet = true },
                            onEditNode: { editingNode = $0 },
                            onShowQRCode: { presentQRCode(for: $0) }
                        )
                    }
                }
                .padding(.horizontal, MacLayout.pageHorizontalPadding)
                .padding(.top, 4)
                .padding(.bottom, MacLayout.pageBottomPadding)
            }
        }
        .sheet(isPresented: $showAddSubscription) {
            AddSubscriptionSheet(appState: appState)
        }
        .sheet(item: $editingSubscription) { sub in
            EditSubscriptionSheet(appState: appState, subscription: sub)
        }
        .sheet(isPresented: $showImportURI) {
            ImportURISheet(appState: appState)
        }
        .sheet(isPresented: $showNewNodeSheet) {
            ManualNodeEditorSheet(appState: appState, existingNode: nil)
        }
        .sheet(item: $editingNode) { node in
            ManualNodeEditorSheet(appState: appState, existingNode: node)
        }
        .sheet(item: $qrCodePayload) { payload in
            NodeQRCodeSheet(payload: payload) { msg, style in
                appState.showToast(msg, style: style)
            }
        }
        .sheet(isPresented: $showNewCustomGroup) {
            CustomGroupEditorSheet(appState: appState, existing: nil)
        }
        .sheet(item: $editingCustomGroup) { group in
            CustomGroupEditorSheet(appState: appState, existing: group)
        }
    }

    private var toolbar: some View {
        HStack(spacing: 10) {
            MacGlassSegmented(
                options: PoliciesSegment.allCases,
                selection: segment,
                metrics: .wide,
                title: \.title,
                onSelect: { segment = $0 }
            )
            MacGlassIconGroup(height: 30) {
                MacGlassIconButton(systemImage: "arrow.clockwise", help: "刷新全部订阅 (⌘R)") {
                    Task { await appState.refreshAllSubscriptions() }
                }
                .disabled(appState.isRefreshingSubscriptions)
                if segment == .subscriptions {
                    let isTestingAny = appState.isTestingAllNodes || !appState.testingNodes.isEmpty
                    let helpText = isTestingAny ? "正在测速…" : (appState.isActive ? "延迟测试 (⌘⇧T)" : "离线延迟测试 (⌘⇧T)")
                    MacGlassIconButton(systemImage: "bolt.fill", help: helpText) {
                        Task { await appState.testAllNodesDelay() }
                    }
                    .disabled(!appState.config.hasActiveNodes || isTestingAny)
                }
                addMenu
            }
        }
    }

    private var addMenu: some View {
        Menu {
            Button("添加订阅链接…") { showAddSubscription = true }
            Button("导入 tsubasa:// / 二维码…") { showImportURI = true }
            Button("从剪贴板导入") {
                Task { await appState.importFromClipboard() }
            }
            Divider()
            Button("手动新建节点…") { showNewNodeSheet = true }
            Button("新建自定义策略组…") { showNewCustomGroup = true }
        } label: {
            Image(systemName: "plus")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .frame(width: 28, height: 26)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("添加订阅、节点或策略组")
    }

    private var groupsContent: some View {
        let cards = displayGroupCards
        let active = cards.first(where: { $0.tag == selectedGroupTag }) ?? cards.first
        return VStack(alignment: .leading, spacing: 18) {
            LazyVGrid(columns: tileColumns, spacing: 12) {
                ForEach(cards, id: \.tag) { group in
                    groupCard(group, isSelected: group.tag == active?.tag)
                }
            }
            if let active {
                PolicyNodeGrid(
                    appState: appState,
                    group: active,
                    filterText: $nodeFilterText,
                    sortByLatency: $sortByLatency,
                    columns: tileColumns,
                    onShowQRCode: { presentQRCode(for: $0) },
                    onEditNode: { editingNode = $0 }
                )
            }
        }
    }

    private var displayGroupCards: [PolicyGroupCardModel] {
        let customByTag = Dictionary(uniqueKeysWithValues: appState.config.customGroups.map { ($0.tag, $0) })
        if !appState.groups.isEmpty {
            var cards: [PolicyGroupCardModel] = []
            var seenTags = Set<String>()
            for live in appState.groups {
                let custom = customByTag[live.tag]
                guard live.type.lowercased() == "selector" || custom != nil else { continue }
                seenTags.insert(live.tag)
                cards.append(
                    PolicyGroupCardModel(
                        tag: live.tag,
                        type: live.type,
                        displayType: custom?.groupType.desktopTitle ?? live.displayType,
                        now: live.now,
                        members: MacOutboundNaming.deduplicated(live.all),
                        customGroup: custom
                    )
                )
            }
            for custom in appState.config.customGroups where !seenTags.contains(custom.tag) {
                cards.append(offlineCustomGroupCard(custom))
            }
            return cards
        }

        let activeNodes = appState.config.activeNodes
        let defaultMembers = MacOutboundNaming.defaultMembers(
            for: TsubasaXConstants.groupDefault,
            activeNodes: activeNodes
        )
        let selected = appState.config.selectedMembers
        var cards = [
            PolicyGroupCardModel(
                tag: TsubasaXConstants.groupDefault,
                type: "selector",
                displayType: "手动选择",
                now: selected[TsubasaXConstants.groupDefault] ?? defaultMembers.first ?? TsubasaXConstants
                    .outboundDirect,
                members: defaultMembers,
                customGroup: nil
            ),
            PolicyGroupCardModel(
                tag: TsubasaXConstants.groupAI,
                type: "selector",
                displayType: "手动选择",
                now: selected[TsubasaXConstants.groupAI] ?? TsubasaXConstants.groupDefault,
                members: MacOutboundNaming.defaultMembers(for: TsubasaXConstants.groupAI, activeNodes: activeNodes),
                customGroup: nil
            ),
            PolicyGroupCardModel(
                tag: TsubasaXConstants.groupDirectCN,
                type: "selector",
                displayType: "手动选择",
                now: selected[TsubasaXConstants.groupDirectCN] ?? TsubasaXConstants.outboundDirect,
                members: MacOutboundNaming.defaultMembers(
                    for: TsubasaXConstants.groupDirectCN,
                    activeNodes: activeNodes
                ),
                customGroup: nil
            ),
        ]
        cards.append(contentsOf: appState.config.customGroups.map(offlineCustomGroupCard))
        return cards
    }

    private func offlineCustomGroupCard(_ custom: CustomGroupConfig) -> PolicyGroupCardModel {
        let now = appState.config.selectedMembers[custom.tag]
            ?? custom.defaultMember
            ?? custom.outbounds.first
            ?? TsubasaXConstants.outboundDirect
        return PolicyGroupCardModel(
            tag: custom.tag,
            type: custom.groupType.rawValue,
            displayType: custom.groupType.desktopTitle,
            now: now,
            members: MacOutboundNaming.deduplicated(custom.outbounds),
            customGroup: custom
        )
    }

    private func groupCard(_ group: PolicyGroupCardModel, isSelected: Bool) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let delay = MacOutboundNaming.delay(for: group.now, groupTag: group.tag, appState: appState)
        let refreshTarget = MacOutboundNaming.delayRefreshTarget(for: group.now, appState: appState)
        let testing = isDelayRefreshing(for: refreshTarget)
        let refreshAction = delayRefreshAction(for: refreshTarget)
        return Button {
            selectedGroupTag = group.tag
        } label: {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(group.tag)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .lineLimit(1)
                    if let custom = group.customGroup {
                        Text(custom.groupType.desktopTitle)
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(MacPalette.subtleFill(scheme), in: Capsule())
                    }
                    Spacer(minLength: 6)
                    PolicyDelayText(
                        member: group.now,
                        delayMS: delay,
                        isTesting: testing,
                        directTitle: "直连"
                    )
                    .hidden()
                }
                Text(MacOutboundNaming.chain(group.now, groups: appState.groups))
                    .font(.system(size: 12))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
            }
            .padding(13)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(isSelected ? PolicyTileStyle.selectedFill(scheme) : MacPalette.cardSurface(scheme), in: shape)
            .overlay(
                shape.strokeBorder(
                    isSelected ? MacPalette.brand(scheme) : MacPalette.separator(scheme),
                    lineWidth: isSelected ? 1.5 : 0.75
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .topTrailing) {
            PolicyDelayText(
                member: group.now,
                delayMS: delay,
                isTesting: testing,
                directTitle: "直连",
                onTap: refreshAction
            )
            .padding(.top, 11)
            .padding(.trailing, 8)
        }
        .contextMenu {
            if let custom = group.customGroup {
                Button("编辑策略组…") {
                    editingCustomGroup = custom
                }
                Button("删除策略组", role: .destructive) {
                    Task { await appState.deleteCustomGroup(id: custom.id) }
                }
            }
        }
    }

    private func presentQRCode(for node: TsubasaNode) {
        guard let uri = appState.formatShareURI(for: node) else {
            appState.showToast("未找到该节点的本地密码，无法生成二维码", style: .warning)
            return
        }
        qrCodePayload = NodeQRCodePayload(nodeName: node.name, shareURI: uri)
    }

    private func delayRefreshAction(for target: MacDelayRefreshTarget?) -> (@MainActor () -> Void)? {
        guard let target else { return nil }
        let state = appState
        switch target {
        case let .singleNode(name):
            return { Task { @MainActor in await state.testSingleNodeDelay(name: name) } }
        case .allNodes:
            return { Task { @MainActor in await state.testAllNodesDelay() } }
        }
    }

    private func isDelayRefreshing(for target: MacDelayRefreshTarget?) -> Bool {
        switch target {
        case let .singleNode(name):
            return appState.testingNodes.contains(name)
        case .allNodes:
            return appState.isTestingAllNodes || !appState.testingNodes.isEmpty
        case nil:
            return false
        }
    }
}

enum PolicyTileStyle {
    static func selectedFill(_ scheme: ColorScheme) -> Color {
        MacPalette.brand(scheme).opacity(scheme == .dark ? 0.16 : 0.08)
    }
}

struct PolicyDelayText: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let member: String
    let delayMS: Int?
    let isTesting: Bool
    var directTitle = "—"
    var onTap: (@MainActor () -> Void)?

    var body: some View {
        let interactive = onTap != nil && !isTesting && !MacOutboundNaming.isDirect(member)
        Group {
            if let onTap, interactive {
                Button(action: onTap) {
                    pillContent(highlighted: isHovered)
                }
                .buttonStyle(.plain)
                .help("延迟测试")
            } else {
                pillContent(highlighted: false)
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovering in
            isHovered = interactive ? hovering : false
        }
        .onChange(of: isTesting) { _, testing in
            if testing {
                isHovered = false
            }
        }
    }

    private func pillContent(highlighted: Bool) -> some View {
        content
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(
                highlighted ? MacPalette.subtleFill(scheme) : Color.clear,
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 5, style: .continuous))
    }

    @ViewBuilder
    private var content: some View {
        let font = Font.system(size: 11.5, weight: .semibold).monospacedDigit()
        if isTesting {
            ProgressView()
                .controlSize(.mini)
        } else if MacOutboundNaming.isDirect(member) {
            Text(directTitle)
                .font(directTitle == "—" ? .system(size: 11.5) : font)
                .foregroundStyle(
                    directTitle == "—" ? MacPalette.tertiaryText(scheme) : MacPalette.secondaryText(scheme)
                )
        } else if let delayMS {
            Text(delayMS > 0 ? "\(delayMS) ms" : "超时")
                .font(font)
                .foregroundStyle(MacPalette.latency(delayMS, scheme))
        } else {
            Text("—")
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
        }
    }
}
