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
    let now: String
    let members: [String]
}

struct PoliciesView: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState

    @State private var segment: PoliciesSegment = .groups
    @State private var selectedGroupTag = TsubasaXConstants.groupDefault
    @State private var nodeFilterText = ""
    @State private var sortByLatency = false
    @State private var showAddSubscription = false
    @State private var showImportURI = false
    @State private var editingNode: TsubasaNode?
    @State private var showNewNodeSheet = false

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
                            onNewNode: { showNewNodeSheet = true },
                            onEditNode: { editingNode = $0 }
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
        .sheet(isPresented: $showImportURI) {
            ImportURISheet(appState: appState)
        }
        .sheet(isPresented: $showNewNodeSheet) {
            ManualNodeEditorSheet(appState: appState, existingNode: nil)
        }
        .sheet(item: $editingNode) { node in
            ManualNodeEditorSheet(appState: appState, existingNode: node)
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
                    MacGlassIconButton(systemImage: "bolt.fill", help: isTestingAny ? "正在测速…" : "延迟测试 (⌘⇧T)") {
                        Task { await appState.testAllNodesDelay() }
                    }
                    .disabled(!appState.isActive || appState.config.activeNodes.isEmpty || isTestingAny)
                }
                addMenu
            }
        }
    }

    private var addMenu: some View {
        Menu {
            Button("添加订阅链接…") { showAddSubscription = true }
            Button("导入 tsubasa:// 链接…") { showImportURI = true }
            Button("从剪贴板导入") {
                Task { await appState.importFromClipboard() }
            }
            Divider()
            Button("手动新建节点…") { showNewNodeSheet = true }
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
        .help("添加订阅或节点")
    }

    private var groupsContent: some View {
        let cards = displayGroupCards
        let active = cards.first(where: { $0.tag == selectedGroupTag }) ?? cards.first
        return VStack(alignment: .leading, spacing: 18) {
            HStack(spacing: 12) {
                ForEach(cards.prefix(3), id: \.tag) { group in
                    groupCard(group, isSelected: group.tag == active?.tag)
                }
            }
            if let active {
                PolicyNodeGrid(
                    appState: appState,
                    group: active,
                    filterText: $nodeFilterText,
                    sortByLatency: $sortByLatency,
                    columns: tileColumns
                )
            }
        }
    }

    private var displayGroupCards: [PolicyGroupCardModel] {
        let selectors = appState.groups.filter { $0.type.lowercased() == "selector" }
        if !selectors.isEmpty {
            return selectors.map {
                PolicyGroupCardModel(tag: $0.tag, now: $0.now, members: MacOutboundNaming.deduplicated($0.all))
            }
        }
        let activeNodes = appState.config.activeNodes
        let defaultMembers = MacOutboundNaming.defaultMembers(
            for: TsubasaXConstants.groupDefault,
            activeNodes: activeNodes
        )
        let selected = appState.config.selectedMembers
        return [
            PolicyGroupCardModel(
                tag: TsubasaXConstants.groupDefault,
                now: selected[TsubasaXConstants.groupDefault] ?? defaultMembers.first ?? TsubasaXConstants
                    .outboundDirect,
                members: defaultMembers
            ),
            PolicyGroupCardModel(
                tag: TsubasaXConstants.groupAI,
                now: selected[TsubasaXConstants.groupAI] ?? TsubasaXConstants.groupDefault,
                members: MacOutboundNaming.defaultMembers(for: TsubasaXConstants.groupAI, activeNodes: activeNodes)
            ),
            PolicyGroupCardModel(
                tag: TsubasaXConstants.groupDirectCN,
                now: selected[TsubasaXConstants.groupDirectCN] ?? TsubasaXConstants.outboundDirect,
                members: MacOutboundNaming.defaultMembers(
                    for: TsubasaXConstants.groupDirectCN,
                    activeNodes: activeNodes
                )
            ),
        ]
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
                HStack {
                    Text(group.tag)
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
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
    }

    private func delayRefreshAction(for target: MacDelayRefreshTarget?) -> (@MainActor () -> Void)? {
        guard appState.isActive, let target else { return nil }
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
