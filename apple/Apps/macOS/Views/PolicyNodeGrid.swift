import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct PolicyNodeGrid: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    let group: PolicyGroupCardModel
    @Binding var filterText: String
    @Binding var sortByLatency: Bool
    let columns: [GridItem]
    let onShowQRCode: (TsubasaNode) -> Void
    let onEditNode: (TsubasaNode) -> Void

    var body: some View {
        let members = orderedMembers
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                MacCardHeader(
                    group.tag,
                    count: members.count,
                    subtitle: group.isSelectable ? nil : "\(group.displayType)（自动调度）"
                ) {
                    HStack(spacing: 8) {
                        filterField
                        sortButton
                        testAllButton
                    }
                }
            }

            if members.isEmpty {
                MacEmptyStateView(
                    symbol: "network.slash",
                    title: group.members.isEmpty ? "暂无可用节点" : "无匹配节点",
                    detail: group.members.isEmpty
                        ? "点击右上角 + 导入订阅或手动添加节点"
                        : "请调整筛选关键字后重试"
                )
                .frame(minHeight: 200)
            } else {
                let nodesByName = Dictionary(
                    appState.config.activeNodes.map { ($0.name, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(members, id: \.self) { member in
                        let node = nodesByName[OutboundDisplayName.logicalTag(for: member)]
                        let delay = MacOutboundNaming.delay(for: member, groupTag: group.tag, appState: appState)
                        let refreshTarget = MacOutboundNaming.delayRefreshTarget(for: member, appState: appState)
                        PolicyNodeTileView(
                            member: member,
                            node: node,
                            tags: compactTags(for: member, node: node),
                            isSelected: member == group.now,
                            isSelectable: group.isSelectable,
                            delayMS: delay,
                            isTesting: isTileDelayRefreshing(for: refreshTarget),
                            onSelect: {
                                guard group.isSelectable else { return }
                                Task { await appState.selectGroupMember(groupTag: group.tag, memberTag: member) }
                            },
                            onRefreshDelay: tileDelayRefreshAction(for: refreshTarget),
                            contextMenuContent: {
                                tileContextMenu(node: node, refreshTarget: refreshTarget)
                            }
                        )
                    }
                }
            }
        }
    }

    private var orderedMembers: [String] {
        let query = filterText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let unique = MacOutboundNaming.deduplicated(group.members)
        let filtered = unique.filter { query.isEmpty || $0.lowercased().contains(query) }
        guard sortByLatency else { return filtered }
        let delays = Dictionary(
            filtered.map { member in
                let delay = MacOutboundNaming.delay(for: member, groupTag: group.tag, appState: appState)
                return (member, delay.flatMap { $0 > 0 ? $0 : nil } ?? Int.max)
            },
            uniquingKeysWith: { first, _ in first }
        )
        return filtered.sorted { lhs, rhs in
            let left = delays[lhs] ?? Int.max
            let right = delays[rhs] ?? Int.max
            return left == right ? lhs < rhs : left < right
        }
    }

    private var filterField: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        return HStack(spacing: 5) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            TextField("筛选节点", text: $filterText)
                .textFieldStyle(.plain)
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.primaryText(scheme))
            if !filterText.isEmpty {
                Button {
                    filterText = ""
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("清除筛选")
            }
        }
        .padding(.horizontal, 9)
        .frame(width: 148, height: 26)
        .background(fieldFill, in: shape)
        .overlay(shape.strokeBorder(MacPalette.separator(scheme), lineWidth: 0.6))
    }

    private var sortButton: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let tint = sortByLatency ? MacPalette.brand(scheme) : MacPalette.secondaryText(scheme)
        return Button {
            sortByLatency.toggle()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: "arrow.up.arrow.down")
                    .font(.system(size: 10))
                Text("延迟")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 9)
            .frame(height: 26)
            .background(sortByLatency ? MacPalette.brand(scheme).opacity(0.10) : fieldFill, in: shape)
            .overlay(
                shape.strokeBorder(
                    sortByLatency ? MacPalette.brand(scheme).opacity(0.45) : MacPalette.separator(scheme),
                    lineWidth: 0.6
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .help(sortByLatency ? "恢复默认顺序" : "按延迟排序")
        .accessibilityAddTraits(sortByLatency ? .isSelected : [])
    }

    private var testAllButton: some View {
        let shape = RoundedRectangle(cornerRadius: 7, style: .continuous)
        let testing = appState.isTestingAllNodes || !appState.testingNodes.isEmpty
        return Button {
            Task { await appState.testAllNodesDelay() }
        } label: {
            Group {
                if testing {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "bolt.fill")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                }
            }
            .frame(width: 28, height: 26)
            .background(fieldFill, in: shape)
            .overlay(shape.strokeBorder(MacPalette.separator(scheme), lineWidth: 0.6))
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .disabled(appState.config.activeNodes.isEmpty || testing)
        .help(testing ? "正在测速…" : (appState.isActive ? "延迟测试 (⌘⇧T)" : "离线延迟测试 (⌘⇧T)"))
        .accessibilityLabel("延迟测试")
    }

    private var fieldFill: Color {
        scheme == .dark ? Color.white.opacity(0.06) : Color.white.opacity(0.85)
    }
}

private extension PolicyNodeGrid {
    // Limit protocol metadata on node tiles to at most 1-2 restrained capsules to prevent visual clutter.
    func compactTags(for member: String, node: TsubasaNode?) -> [PolicyNodeCapsuleTag] {
        if let node {
            var result = [PolicyNodeCapsuleTag(text: node.transport.uppercased(), isAccent: true)]
            if let lookSummary = AppStrings.nodeLookSummary(
                look: node.look,
                sni: node.sni,
                language: appState.config.settings.language
            ), !lookSummary.isEmpty {
                result.append(PolicyNodeCapsuleTag(text: lookSummary, isAccent: false))
            } else {
                let host = DesktopServerAddress.host(of: node.server)
                if !host.isEmpty {
                    result.append(PolicyNodeCapsuleTag(text: host, isAccent: false))
                }
            }
            return Array(result.prefix(2))
        }

        switch member {
        case TsubasaXConstants.groupAuto:
            let best = appState.groups.first(where: { $0.tag == TsubasaXConstants.groupAuto })?.now ?? ""
            var result = [PolicyNodeCapsuleTag(text: "自动测速", isAccent: true)]
            if !best.isEmpty {
                result.append(PolicyNodeCapsuleTag(text: MacOutboundNaming.display(best), isAccent: false))
            }
            return result
        case TsubasaXConstants.groupFallback:
            return [PolicyNodeCapsuleTag(text: "故障转移", isAccent: true)]
        case TsubasaXConstants.outboundDirect, "direct":
            return [PolicyNodeCapsuleTag(text: "Direct", isAccent: false)]
        default:
            let nested = appState.groups.first(where: { $0.tag == member })?.now ?? ""
            var result = [PolicyNodeCapsuleTag(text: "策略组", isAccent: true)]
            if !nested.isEmpty {
                result.append(PolicyNodeCapsuleTag(text: MacOutboundNaming.display(nested), isAccent: false))
            }
            return result
        }
    }

    @ViewBuilder
    func tileContextMenu(node: TsubasaNode?, refreshTarget: MacDelayRefreshTarget?) -> some View {
        if case let .singleNode(nodeName) = refreshTarget {
            Button("延迟测试") {
                let state = appState
                Task { @MainActor in await state.testSingleNodeDelay(name: nodeName) }
            }
            .disabled(appState.testingNodes.contains(nodeName))
        }
        if let node {
            Divider()
            Button("复制分享链接") {
                appState.copyNodeShareURI(node)
            }
            Button("显示二维码…") {
                onShowQRCode(node)
            }
            Button("编辑节点…") {
                onEditNode(node)
            }
        }
    }

    func tileDelayRefreshAction(for target: MacDelayRefreshTarget?) -> (@MainActor () -> Void)? {
        guard let target else { return nil }
        let state = appState
        switch target {
        case let .singleNode(name):
            return { Task { @MainActor in await state.testSingleNodeDelay(name: name) } }
        case .allNodes:
            return { Task { @MainActor in await state.testAllNodesDelay() } }
        }
    }

    func isTileDelayRefreshing(for target: MacDelayRefreshTarget?) -> Bool {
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

private struct PolicyNodeCapsuleTag: Identifiable {
    let text: String
    let isAccent: Bool

    var id: String {
        "\(isAccent)-\(text)"
    }
}

private struct PolicyNodeTileView<MenuContent: View>: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false

    let member: String
    let node: TsubasaNode?
    let tags: [PolicyNodeCapsuleTag]
    let isSelected: Bool
    let isSelectable: Bool
    let delayMS: Int?
    let isTesting: Bool
    let onSelect: () -> Void
    let onRefreshDelay: (@MainActor () -> Void)?
    @ViewBuilder let contextMenuContent: () -> MenuContent

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let title = MacOutboundNaming.isDirect(member) ? "直连" : MacOutboundNaming.display(member)
        let strokeColor: Color = if isSelected {
            MacPalette.brand(scheme)
        } else if isHovered, isSelectable {
            MacPalette.brand(scheme).opacity(scheme == .dark ? 0.40 : 0.32)
        } else {
            MacPalette.separator(scheme)
        }

        Button(action: onSelect) {
            VStack(alignment: .leading, spacing: 10) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if isSelected {
                        Image(systemName: "checkmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MacPalette.brand(scheme))
                    }
                }

                Spacer(minLength: 0)

                HStack(spacing: 5) {
                    HStack(spacing: 4) {
                        ForEach(tags) { tag in
                            nodeCapsule(tag)
                        }
                    }
                    Spacer(minLength: 4)
                    PolicyDelayText(member: member, delayMS: delayMS, isTesting: isTesting)
                        .hidden()
                }
            }
            .padding(13)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                isSelected
                    ? PolicyTileStyle.selectedFill(scheme)
                    :
                    (isHovered && isSelectable ? PolicyTileStyle.hoveredFill(scheme) : MacPalette
                        .cardSurface(scheme)),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    strokeColor,
                    lineWidth: isSelected ? 1.5 : (isHovered && isSelectable ? 1.0 : 0.7)
                )
            )
            .shadow(
                color: scheme == .dark ? .clear : Color.black.opacity(isSelected ? 0.02 : 0.03),
                radius: 6,
                y: 2
            )
            .contentShape(shape)
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .onHover { isHovered = $0 }
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .bottomTrailing) {
            PolicyDelayText(
                member: member,
                delayMS: delayMS,
                isTesting: isTesting,
                onTap: onRefreshDelay
            )
            .padding(.bottom, 11)
            .padding(.trailing, 11)
        }
        .contextMenu {
            contextMenuContent()
        }
    }

    private func nodeCapsule(_ tag: PolicyNodeCapsuleTag) -> some View {
        let tint = tag.isAccent ? MacPalette.brand(scheme) : MacPalette.secondaryText(scheme)
        let fill = tag.isAccent
            ? tint.opacity(scheme == .dark ? 0.16 : 0.09)
            : MacPalette.subtleFill(scheme)
        return Text(verbatim: tag.text)
            .font(.system(size: 10, weight: tag.isAccent ? .semibold : .medium))
            .foregroundStyle(tint)
            .lineLimit(1)
            .truncationMode(.middle)
            .padding(.horizontal, 6)
            .padding(.vertical, 2.5)
            .background(fill, in: Capsule())
    }
}
