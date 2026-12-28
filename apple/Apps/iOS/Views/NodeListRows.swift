import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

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
        VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            HStack(spacing: TsubasaXSpacing.sm) {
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
                            TsubasaXCapabilityBadge("已暂停")
                        }
                        Spacer()
                        Text("\(visibleCount)")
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
                        Button("更新", systemImage: "arrow.triangle.2.circlepath") {
                            Task { try? await appState.refreshSubscription(id: sub.id) }
                        }
                        Button("编辑", systemImage: "pencil", action: onEdit)
                        Divider()
                        Button("删除", systemImage: "trash", role: .destructive, action: onRequestDelete)
                    } label: {
                        Image(systemName: "ellipsis.circle")
                            .font(.body)
                            .foregroundStyle(.secondary)
                            .frame(width: 44, height: 44)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("订阅“\(sub.name)”操作")
                }
            }

            if let userInfo = sub.userInfo {
                TsubasaXSubscriptionUserInfoBar(userInfo: userInfo, now: appState.lastForegroundDate)
                    .padding(.leading, 20)
            }

            if let err = sub.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(TsubasaXPalette.danger(for: colorScheme))
            }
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
        let lookSummary = AppStrings.nodeLookSummary(
            look: node.look,
            sni: node.sni,
            language: appState.config.settings.language
        )

        HStack(spacing: 10) {
            Button(action: onInspect) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(node.name)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !node.enabled {
                            TsubasaXCapabilityBadge("停用")
                        }
                    }
                    Text("\(node.transport.uppercased()) · \(node.server)")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    if let lookSummary {
                        Text(lookSummary)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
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
                        isDisabled: appState.isTransitioning
                    )
                    .frame(minWidth: 44, minHeight: 44, alignment: .trailing)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(appState.isTransitioning)
                .accessibilityLabel("测速 \(node.name)")
            }
        }
        .opacity(node.enabled ? 1.0 : 0.48)
        .padding(.vertical, 2)
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            if !appState.isTransitioning, node.enabled {
                Button("测速") {
                    Task { await appState.testNodeDelay(tag: node.name) }
                }
                .tint(TsubasaXPalette.transitioning(for: colorScheme))
            }
            Button(node.enabled ? "停用" : "启用") {
                appState.toggleNodeEnabled(id: node.id)
            }
            .tint(TsubasaXPalette.warning(for: colorScheme))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("删除", role: .destructive, action: onRequestDelete)
        }
    }
}

struct PolicyGroupDetailView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var selectionCounter = 0
    let group: GroupSnapshotInfo

    private let columns = [
        GridItem(.flexible(), spacing: 10),
        GridItem(.flexible(), spacing: 10),
    ]

    var body: some View {
        let liveGroup = (appState.isTunnelActive
            ? appState.telemetry.groups.first(where: { $0.tag == group.tag })
            : nil) ?? group
        let selectedMember = (appState.isTunnelActive
            ? appState.telemetry.groups.first(where: { $0.tag == group.tag })?.now
            : nil)
            ?? appState.config.selectedMembers[liveGroup.tag]
            ?? liveGroup.now
        let canSelect = liveGroup.type == "selector"

        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                if !canSelect {
                    Text("\(OutboundDisplayName.groupTypeTitle(for: liveGroup.type)) · 自动调度")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(liveGroup.all, id: \.self) { member in
                        Button {
                            guard canSelect else { return }
                            selectionCounter += 1
                            Task { await appState.selectOutbound(group: liveGroup.tag, outbound: member) }
                        } label: {
                            TsubasaXNodeGridTile(
                                name: OutboundDisplayName.displayName(for: member),
                                subtitle: memberSubtitle(member),
                                delayMS: appState.telemetry.nodeDelays[member],
                                isTesting: appState.telemetry.testingNodeTags.contains(member),
                                isSelected: member == selectedMember,
                                isDisabled: appState.isTransitioning
                            )
                        }
                        .buttonStyle(TsubasaXCardPressButtonStyle())
                        .disabled(!canSelect)
                    }
                }
            }
            .padding(TsubasaXSpacing.lg)
            .tsubasaxReadableWidth(TsubasaXLayout.compactReadableMaxWidth)
        }
        .background(TsubasaXPalette.canvasBackground(for: colorScheme))
        .navigationTitle(liveGroup.tag)
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: selectionCounter)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    Task { await appState.testGroupDelay(groupTag: liveGroup.tag) }
                } label: {
                    Image(systemName: "speedometer")
                }
                .disabled(appState.isTransitioning || !appState.config.hasActiveNodes)
                .accessibilityLabel("测速")
            }
        }
    }

    private func memberSubtitle(_ member: String) -> String {
        if member == TsubasaXConstants.groupAuto { return "自动优选" }
        if member == TsubasaXConstants.groupFallback { return "故障转移" }
        if member == TsubasaXConstants.outboundDirect { return "直连" }
        if let node = appState.config.nodes.first(where: { $0.name == member }) {
            if let lookSummary = AppStrings.nodeLookSummary(
                look: node.look,
                sni: node.sni,
                language: appState.config.settings.language
            ) {
                return "\(node.transport.uppercased()) · \(lookSummary)"
            }
            return node.transport.uppercased()
        }
        return "策略"
    }
}
