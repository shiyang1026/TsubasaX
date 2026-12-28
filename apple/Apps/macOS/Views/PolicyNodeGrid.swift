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
                Text(group.tag)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("\(members.count) 项")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                if !group.isSelectable {
                    Text("\(group.displayType)（自动调度）")
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 2)
                        .background(MacPalette.subtleFill(scheme), in: Capsule())
                }
                Spacer()
                filterField
                sortButton
                testAllButton
            }

            if members.isEmpty {
                emptyState
            } else {
                let nodesByName = Dictionary(
                    appState.config.activeNodes.map { ($0.name, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(members, id: \.self) { member in
                        tile(member, node: nodesByName[OutboundDisplayName.logicalTag(for: member)])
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
        }
        .padding(.horizontal, 9)
        .frame(width: 132, height: 26)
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

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "network.slash")
                .font(.system(size: 20))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            Text(group.members.isEmpty ? "暂无可用节点" : "无匹配节点")
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MacPalette.primaryText(scheme))
            Text(group.members.isEmpty ? "点击右上角 + 导入订阅或手动添加节点" : "请调整筛选关键字")
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
        }
        .frame(maxWidth: .infinity, minHeight: 200)
    }
}

private extension PolicyNodeGrid {
    func tile(_ member: String, node: TsubasaNode?) -> some View {
        let isSelected = member == group.now
        let delay = MacOutboundNaming.delay(for: member, groupTag: group.tag, appState: appState)
        let refreshTarget = MacOutboundNaming.delayRefreshTarget(for: member, appState: appState)
        let testing = isTileDelayRefreshing(for: refreshTarget)
        let refreshAction = tileDelayRefreshAction(for: refreshTarget)

        return Button {
            guard group.isSelectable else { return }
            Task { await appState.selectGroupMember(groupTag: group.tag, memberTag: member) }
        } label: {
            tileCardBody(
                member: member,
                node: node,
                isSelected: isSelected,
                delay: delay,
                testing: testing
            )
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .overlay(alignment: .bottomTrailing) {
            PolicyDelayText(
                member: member,
                delayMS: delay,
                isTesting: testing,
                onTap: refreshAction
            )
            .padding(.bottom, 11)
            .padding(.trailing, 8)
        }
        .contextMenu {
            tileContextMenu(node: node, refreshTarget: refreshTarget)
        }
    }

    func tileCardBody(
        member: String,
        node: TsubasaNode?,
        isSelected: Bool,
        delay: Int?,
        testing: Bool
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let title = MacOutboundNaming.isDirect(member) ? "直连" : MacOutboundNaming.display(member)
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .lineLimit(1)
                Spacer(minLength: 2)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.system(size: 13))
                        .foregroundStyle(MacPalette.brand(scheme))
                }
            }
            HStack {
                Text(subtitle(for: member, node: node))
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
                Spacer(minLength: 4)
                PolicyDelayText(member: member, delayMS: delay, isTesting: testing)
                    .hidden()
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(isSelected ? PolicyTileStyle.selectedFill(scheme) : MacPalette.cardSurface(scheme), in: shape)
        .overlay(
            shape.strokeBorder(
                isSelected ? MacPalette.brand(scheme) : MacPalette.separator(scheme),
                lineWidth: isSelected ? 1.4 : 0.7
            )
        )
        .shadow(
            color: scheme == .dark ? .clear : Color.black.opacity(isSelected ? 0.02 : 0.03),
            radius: 6,
            y: 2
        )
        .contentShape(shape)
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

    func subtitle(for member: String, node: TsubasaNode?) -> String {
        if let node {
            if let lookSummary = AppStrings.nodeLookSummary(
                look: node.look,
                sni: node.sni,
                language: appState.config.settings.language
            ) {
                return "\(node.transport.uppercased()) · \(lookSummary)"
            }
            return "\(node.transport.uppercased()) · \(DesktopServerAddress.host(of: node.server))"
        }
        switch member {
        case TsubasaXConstants.groupAuto:
            let best = appState.groups.first(where: { $0.tag == TsubasaXConstants.groupAuto })?.now ?? ""
            return best.isEmpty ? "自动选择最低延迟" : "最低延迟 · \(MacOutboundNaming.display(best))"
        case TsubasaXConstants.groupFallback:
            return "按序自动切换"
        case TsubasaXConstants.outboundDirect, "direct":
            return "Direct"
        default:
            let nested = appState.groups.first(where: { $0.tag == member })?.now ?? ""
            return nested.isEmpty ? "策略出口" : "策略组 · \(MacOutboundNaming.display(nested))"
        }
    }
}
