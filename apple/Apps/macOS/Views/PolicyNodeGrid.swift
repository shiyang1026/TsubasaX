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
                Spacer()
                filterField
                sortButton
            }

            if members.isEmpty {
                emptyState
            } else {
                let nodesByName = Dictionary(
                    appState.config.nodes.map { ($0.name, $0) },
                    uniquingKeysWith: { first, _ in first }
                )
                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(members, id: \.self) { member in
                        tile(member, node: nodesByName[member])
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

    private func tile(_ member: String, node: TsubasaNode?) -> some View {
        let isSelected = member == group.now
        let shape = RoundedRectangle(cornerRadius: 12, style: .continuous)
        let delay = MacOutboundNaming.delay(for: member, groupTag: group.tag, appState: appState)
        let title = MacOutboundNaming.isDirect(member) ? "直连" : member

        return Button {
            Task { await appState.selectGroupMember(groupTag: group.tag, memberTag: member) }
        } label: {
            VStack(alignment: .leading, spacing: 8) {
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
                    PolicyDelayText(member: member, delayMS: delay, isTesting: appState.testingNodes.contains(member))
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
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
        .contextMenu {
            if node != nil {
                Button("测试此节点延迟") {
                    Task { await appState.testSingleNodeDelay(name: member) }
                }
                .disabled(!appState.isActive)
            }
        }
    }

    private func subtitle(for member: String, node: TsubasaNode?) -> String {
        if let node {
            return "\(node.transport.uppercased()) · \(DesktopServerAddress.host(of: node.server))"
        }
        switch member {
        case TsubasaXConstants.groupAuto:
            let best = appState.groups.first(where: { $0.tag == TsubasaXConstants.groupAuto })?.now ?? ""
            return best.isEmpty ? "自动选择最低延迟" : "最低延迟 · \(best)"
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
