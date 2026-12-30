import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

// Differentiate-Without-Color semantic latency pill used across policies, nodes, and pickers.
struct SemanticLatencyPill: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    let delayMS: Int?
    var isTesting = false
    var isDisabled = false

    var body: some View {
        if isTesting {
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.mini)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.05),
                in: Capsule()
            )
            .accessibilityLabel("测速中")
        } else if let ms = delayMS {
            let tier = LatencyTier.classify(ms)
            let tint = TsubasaXPalette.latencyColor(for: tier, colorScheme: colorScheme)
            let label = ms > 0 ? "\(ms) ms" : "超时"
            HStack(spacing: 3) {
                Image(systemName: tier.symbolName)
                    .font(.system(size: 10, weight: .bold))
                    .accessibilityHidden(true)
                Text(label)
                    .font(.caption2.weight(.semibold).monospacedDigit())
                    .contentTransition(.numericText())
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                tint.opacity(colorScheme == .dark ? 0.20 : 0.12),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(
                        tint.opacity(contrast == .increased ? 0.50 : 0.20),
                        lineWidth: contrast == .increased ? 1.0 : 0.5
                    )
            )
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(ms > 0 ? "\(ms) 毫秒，\(tier.accessibilityDescription)" : "超时")
        } else {
            HStack(spacing: 3) {
                if !isDisabled {
                    Image(systemName: "speedometer")
                        .font(.system(size: 10, weight: .semibold))
                        .accessibilityHidden(true)
                }
                Text(isDisabled ? "—" : "测速")
                    .font(.caption2.weight(.medium))
            }
            .foregroundStyle(isDisabled ? .tertiary : .secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 4)
            .background(
                Color.primary.opacity(colorScheme == .dark ? 0.08 : 0.045),
                in: Capsule()
            )
            .fixedSize(horizontal: true, vertical: false)
            .accessibilityLabel(isDisabled ? "未测速" : "测试延迟")
        }
    }
}

struct PolicyGroupSummaryCard: View {
    @Environment(\.colorScheme) private var colorScheme
    let tag: String
    let groupType: String
    let chainText: String
    let typeLabel: String
    let delayMS: Int?
    let isCustom: Bool

    var body: some View {
        let iconMeta = groupIconAppearance
        TsubasaXSurfaceCard(padding: 15) {
            HStack(spacing: 12) {
                TsubasaXIconBadge(iconMeta.symbol, tint: iconMeta.tint, size: 36, style: .soft)

                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(tag)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isCustom {
                            TsubasaXCapabilityBadge("自定义", tint: TsubasaXPalette.brand(for: colorScheme))
                        }
                    }

                    Text(chainText)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: TsubasaXSpacing.sm)

                if let delayMS {
                    SemanticLatencyPill(delayMS: delayMS)
                } else {
                    TsubasaXCapabilityBadge(typeLabel, tint: .secondary)
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
        .fixedSize(horizontal: false, vertical: true)
    }

    private var groupIconAppearance: (symbol: String, tint: Color) {
        if tag == TsubasaXConstants.groupDefault {
            return ("paperplane.fill", TsubasaXPalette.brand(for: colorScheme))
        }
        if tag == TsubasaXConstants.groupAI {
            return ("sparkles", .indigo)
        }
        if tag == TsubasaXConstants.groupDirectCN {
            return ("arrow.forward.circle.fill", TsubasaXPalette.connected(for: colorScheme))
        }
        if groupType == "urltest" {
            return ("bolt.fill", TsubasaXPalette.warning(for: colorScheme))
        }
        if groupType == "fallback" {
            return ("arrow.triangle.branch", TsubasaXPalette.badgeOrange(for: colorScheme))
        }
        return ("square.stack.3d.up.fill", TsubasaXPalette.badgeBlue(for: colorScheme))
    }
}

struct PolicyMemberTileCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    let name: String
    let badgeText: String
    let delayMS: Int?
    let isTesting: Bool
    let isSelected: Bool
    let isDisabled: Bool

    var body: some View {
        let brand = TsubasaXPalette.brand(for: colorScheme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 6) {
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .multilineTextAlignment(.leading)

                Spacer(minLength: 2)

                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(brand)
                        .accessibilityHidden(true)
                }
            }

            Spacer(minLength: 0)

            HStack(spacing: 6) {
                TsubasaXCapabilityBadge(badgeText, tint: isSelected ? brand : .secondary)
                Spacer(minLength: 2)
                SemanticLatencyPill(delayMS: delayMS, isTesting: isTesting, isDisabled: isDisabled)
            }
        }
        .padding(13)
        .frame(maxWidth: .infinity, minHeight: 82, maxHeight: .infinity, alignment: .topLeading)
        .background(
            isSelected
                ? brand.opacity(colorScheme == .dark ? 0.16 : 0.09)
                : TsubasaXPalette.cardSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? brand
                        : (colorScheme == .dark
                            ? Color.white.opacity(contrast == .increased ? 0.24 : 0.08)
                            : Color.black.opacity(contrast == .increased ? 0.18 : 0.05)),
                    lineWidth: isSelected ? 1.5 : 0.6
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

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
            HStack(spacing: 10) {
                Button(action: onToggleCollapse) {
                    HStack(spacing: 10) {
                        TsubasaXIconBadge(
                            "icloud.and.arrow.down.fill",
                            tint: sub.enabled ? TsubasaXPalette.brand(for: colorScheme) : .secondary,
                            size: 28,
                            style: .soft
                        )
                        Text(sub.name)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if !sub.enabled {
                            TsubasaXCapabilityBadge("已暂停")
                        }
                        Spacer(minLength: 4)
                        Text("\(visibleCount)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(
                                Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.055),
                                in: Capsule()
                            )
                        Image(systemName: isCollapsed ? "chevron.right" : "chevron.down")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.tertiary)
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
                            .frame(width: 40, height: 40)
                            .contentShape(Rectangle())
                    }
                    .accessibilityLabel("订阅“\(sub.name)”操作")
                }
            }

            if let userInfo = sub.userInfo {
                TsubasaXSubscriptionUserInfoBar(userInfo: userInfo, now: appState.lastForegroundDate)
                    .padding(.leading, 38)
            }

            if let err = sub.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(TsubasaXPalette.danger(for: colorScheme))
                    .padding(.leading, 38)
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

    private var isActiveNode: Bool {
        let current = OutboundDisplayName.logicalTag(for: appState.currentSelectedDefaultOutbound)
        return current == node.name
    }

    private var shortLookTag: String? {
        switch node.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "quic":
            return "QUIC 伪装"
        case "tls":
            return "TLS 伪装"
        default:
            return nil
        }
    }

    var body: some View {
        let delay = appState.telemetry.nodeDelays[node.name]
        let testing = appState.telemetry.testingNodeTags.contains(node.name)
        let brand = TsubasaXPalette.brand(for: colorScheme)
        let badgeTint: Color = if !node.enabled {
            .secondary
        } else if isActiveNode {
            brand
        } else {
            TsubasaXPalette.badgeBlue(for: colorScheme)
        }

        HStack(spacing: 10) {
            Button(action: onInspect) {
                HStack(spacing: 11) {
                    TsubasaXIconBadge(
                        isActiveNode ? "bolt.shield.fill" : "server.rack",
                        tint: badgeTint,
                        size: 32,
                        style: isActiveNode ? .gradient : .soft
                    )

                    VStack(alignment: .leading, spacing: 5) {
                        HStack(spacing: 5) {
                            Text(node.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                            if isActiveNode {
                                Image(systemName: "checkmark.circle.fill")
                                    .font(.caption.weight(.bold))
                                    .foregroundStyle(brand)
                                    .accessibilityLabel("当前使用")
                            }
                        }

                        HStack(spacing: 6) {
                            TsubasaXCapabilityBadge(
                                node.transport.uppercased(),
                                tint: isActiveNode ? brand : .secondary
                            )
                            if !node.enabled {
                                TsubasaXCapabilityBadge("已停用", tint: TsubasaXPalette.warning(for: colorScheme))
                            } else if let lookTag = shortLookTag {
                                TsubasaXCapabilityBadge(lookTag, tint: TsubasaXPalette.downloadChart(for: colorScheme))
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if node.enabled {
                Button {
                    Task { await appState.testNodeDelay(tag: node.name) }
                } label: {
                    SemanticLatencyPill(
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
        .opacity(node.enabled ? 1.0 : 0.52)
        .padding(.vertical, 3)
        .listRowBackground(
            isActiveNode
                ? brand.opacity(colorScheme == .dark ? 0.14 : 0.07)
                : nil
        )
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
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12),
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
            VStack(alignment: .leading, spacing: 14) {
                TsubasaXSectionHeader(
                    OutboundDisplayName.groupTypeTitle(for: liveGroup.type),
                    count: liveGroup.all.count,
                    subtitle: canSelect ? "轻点卡片切换节点" : "自动调度策略",
                    actionSymbol: "speedometer",
                    actionAccessibilityLabel: "测试该组延迟",
                    isDisabled: appState.isTransitioning || !appState.config.hasActiveNodes
                ) {
                    Task { await appState.testGroupDelay(groupTag: liveGroup.tag) }
                }

                LazyVGrid(columns: columns, spacing: 12) {
                    ForEach(liveGroup.all, id: \.self) { member in
                        Button {
                            guard canSelect else { return }
                            selectionCounter += 1
                            Task { await appState.selectOutbound(group: liveGroup.tag, outbound: member) }
                        } label: {
                            PolicyMemberTileCard(
                                name: OutboundDisplayName.displayName(for: member),
                                badgeText: memberBadge(member),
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
            .padding(.horizontal, TsubasaXSpacing.lg)
            .padding(.top, TsubasaXSpacing.md)
            .padding(.bottom, 40)
            .tsubasaxReadableWidth(TsubasaXLayout.compactReadableMaxWidth)
        }
        .background(TsubasaXPalette.canvasBackground(for: colorScheme))
        .navigationTitle(liveGroup.tag)
        .navigationBarTitleDisplayMode(.inline)
        .sensoryFeedback(.selection, trigger: selectionCounter)
    }

    private func memberBadge(_ member: String) -> String {
        if member == TsubasaXConstants.groupAuto { return "自动优选" }
        if member == TsubasaXConstants.groupFallback { return "故障转移" }
        if member == TsubasaXConstants.outboundDirect { return "直连" }
        if let node = appState.config.nodes.first(where: { $0.name == member }) {
            return node.transport.uppercased()
        }
        return "策略"
    }
}
