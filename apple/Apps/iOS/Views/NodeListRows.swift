import OroDesignSystem
import OroShared
import SwiftUI

struct SubscriptionHeaderRow: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let sub: SubscriptionSource
    let visibleCount: Int
    let isCollapsed: Bool
    let onToggleCollapse: @MainActor () -> Void
    let onEdit: @MainActor () -> Void
    let onRequestDelete: @MainActor () -> Void

    var body: some View {
        let isRefreshing = appState.refreshingSubscriptionIDs.contains(sub.id)
        VStack(alignment: .leading, spacing: OroSpacing.xs) {
            HStack(spacing: OroSpacing.sm) {
                Button(action: onToggleCollapse) {
                    HStack(spacing: 6) {
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 14)
                        Text(sub.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                        if !sub.enabled {
                            OroCapabilityBadge("已暂停")
                        }
                        Spacer()
                        Text("\(visibleCount) 个节点")
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityValue(isCollapsed ? "已折叠" : "已展开")

                if isRefreshing {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Menu {
                        Button("立即刷新", systemImage: "arrow.triangle.2.circlepath") {
                            Task { try? await appState.refreshSubscription(id: sub.id) }
                        }
                        Button("编辑订阅", systemImage: "pencil") {
                            onEdit()
                        }
                        Divider()
                        Button("删除订阅", systemImage: "trash", role: .destructive) {
                            onRequestDelete()
                        }
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("订阅“\(sub.name)”更多操作")
                }
            }

            if let updated = sub.lastUpdatedAt {
                Text("更新于 \(updated.formatted(date: .abbreviated, time: .shortened))")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            if let err = sub.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(OroPalette.danger(for: colorScheme))
            }
        }
        .padding(.vertical, 2)
    }
}

struct PolicyGroupRowView: View {
    let group: GroupSnapshotInfo
    let isCustom: Bool

    var body: some View {
        HStack(spacing: OroSpacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(group.tag)
                        .font(.subheadline.weight(.medium))
                    if isCustom {
                        OroCapabilityBadge("自定义")
                    }
                }
                Text(OutboundDisplayName.groupTypeTitle(for: group.type))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
            Spacer()
            Text(OutboundDisplayName.displayName(for: group.now))
                .font(.footnote)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
    }
}

struct NodePoolRowView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let node: TsubasaNode
    let onInspect: @MainActor () -> Void
    let onRequestDelete: @MainActor () -> Void

    var body: some View {
        let delay = appState.telemetry.nodeDelays[node.name]
        let testing = appState.telemetry.testingNodeTags.contains(node.name)

        HStack(spacing: 10) {
            Button(action: onInspect) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(node.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !node.enabled {
                            OroCapabilityBadge("已停用")
                        }
                    }
                    Text(node.server)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if node.enabled {
                Button {
                    Task { await appState.testNodeDelay(tag: node.name) }
                } label: {
                    LatencyBadgeView(
                        delayMS: delay,
                        isTesting: testing,
                        isDisabled: !appState.isTunnelActive
                    )
                }
                .buttonStyle(.plain)
                .disabled(!appState.isTunnelActive)
                .accessibilityLabel(appState.isTunnelActive ? "测试 \(node.name) 延迟" : "连接代理后可测速")
            }
        }
        .opacity(node.enabled ? 1.0 : 0.52)
        .padding(.vertical, 2)
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if appState.isTunnelActive, node.enabled {
                Button("测速") {
                    Task { await appState.testNodeDelay(tag: node.name) }
                }
                .tint(OroPalette.transitioning(for: colorScheme))
            }
            Button(node.enabled ? "停用" : "启用") {
                appState.toggleNodeEnabled(id: node.id)
            }
            .tint(OroPalette.warning(for: colorScheme))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("删除", role: .destructive) {
                onRequestDelete()
            }
        }
    }
}

struct PolicyGroupDetailView: View {
    @Environment(AppState.self) private var appState
    let group: GroupSnapshotInfo

    var body: some View {
        let liveGroup = appState.telemetry.groups.first(where: { $0.tag == group.tag }) ?? group
        let selectedMember = appState.telemetry.groups.first(where: { $0.tag == group.tag })?.now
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
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: selectedMember)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("测速") {
                    Task { await appState.testGroupDelay(groupTag: liveGroup.tag) }
                }
                .disabled(!appState.isTunnelActive)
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
        let isTesting = appState.telemetry.testingNodeTags.contains(member)
        let delay = appState.telemetry.nodeDelays[member]

        Button {
            guard canSelect else { return }
            Task { await appState.selectOutbound(group: groupTag, outbound: member) }
        } label: {
            HStack {
                Text(OutboundDisplayName.displayName(for: member))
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
