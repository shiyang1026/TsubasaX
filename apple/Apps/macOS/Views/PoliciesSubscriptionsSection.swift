import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct PoliciesSubscriptionsSection: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    let onAddSubscription: () -> Void
    let onEditSubscription: (SubscriptionSource) -> Void
    let onNewNode: () -> Void
    let onEditNode: (TsubasaNode) -> Void
    let onShowQRCode: (TsubasaNode) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 18) {
            section(
                title: "订阅源",
                count: appState.config.subscriptions.count,
                actionTitle: "添加订阅",
                action: onAddSubscription
            ) {
                if appState.config.subscriptions.isEmpty {
                    emptyRow("尚未添加订阅源，可点击「添加订阅」或右上角 + 导入。")
                } else {
                    ForEach(Array(appState.config.subscriptions.enumerated()), id: \.element.id) { index, sub in
                        if index > 0 { rowDivider }
                        SubscriptionSourceRow(
                            subscription: sub,
                            onEdit: { onEditSubscription(sub) },
                            onRefresh: { Task { await appState.refreshSubscription(id: sub.id) } },
                            onDelete: { Task { await appState.deleteSubscription(id: sub.id) } }
                        )
                    }
                }
            }

            section(
                title: "全部节点",
                count: appState.config.nodes.count,
                actionTitle: "新建节点",
                action: onNewNode
            ) {
                if appState.config.nodes.isEmpty {
                    emptyRow("暂无节点记录。")
                } else {
                    ForEach(Array(appState.config.nodes.enumerated()), id: \.element.id) { index, node in
                        if index > 0 { rowDivider }
                        SubscriptionNodeRow(
                            node: node,
                            delayMS: appState.nodeDelays[node.name].flatMap(\.self),
                            isTesting: appState.testingNodes.contains(node.name),
                            lookSummary: AppStrings.nodeLookSummary(
                                look: node.look,
                                sni: node.sni,
                                language: appState.config.settings.language
                            ),
                            onToggleEnabled: { enabled in
                                var updated = node
                                updated.enabled = enabled
                                let snapshot = updated
                                let state = appState
                                Task { @MainActor in
                                    await state.saveManualNode(snapshot, password: "", viaPassword: "")
                                }
                            },
                            onTestDelay: delayTapAction(for: node),
                            onCopyShareURI: { appState.copyNodeShareURI(node) },
                            onShowQRCode: { onShowQRCode(node) },
                            onEdit: { onEditNode(node) },
                            onDelete: { Task { await appState.deleteNode(id: node.id) } }
                        )
                    }
                }
            }
        }
    }

    private var rowDivider: some View {
        Rectangle()
            .fill(MacPalette.separator(scheme))
            .frame(height: 0.5)
            .padding(.leading, 16)
    }

    private func section(
        title: String,
        count: Int,
        actionTitle: String,
        action: @escaping () -> Void,
        @ViewBuilder rows: () -> some View
    ) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            MacCardHeader(title, count: count) {
                MacSmallButton(title: actionTitle, systemImage: "plus", action: action)
            }
            MacCard(padding: 0, cornerRadius: 12) {
                VStack(spacing: 0) {
                    rows()
                }
            }
        }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(MacPalette.secondaryText(scheme))
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func delayTapAction(for node: TsubasaNode) -> (@MainActor () -> Void)? {
        guard node.enabled else { return nil }
        let state = appState
        let name = node.name
        return { Task { @MainActor in await state.testSingleNodeDelay(name: name) } }
    }
}

private struct SubscriptionSourceRow: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let subscription: SubscriptionSource
    let onEdit: () -> Void
    let onRefresh: () -> Void
    let onDelete: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(subscription.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                            .lineLimit(1)
                        TsubasaXCapabilityBadge(subscription.cadence.desktopTitle, tint: .secondary)
                        if !subscription.enabled {
                            TsubasaXCapabilityBadge("已停用", tint: MacPalette.warning(scheme))
                        } else if let err = subscription.lastError, !err.isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(MacPalette.warning(scheme))
                                .help(err)
                        }
                    }
                    Text(verbatim: TsubasaXLogging.redactText(subscription.url))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .opacity(subscription.enabled ? 1 : 0.65)

                Spacer(minLength: 12)

                Text(verbatim: "\(String(subscription.nodeCount)) 节点")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .fixedSize()

                HStack(spacing: 2) {
                    SubscriptionRowIconButton(symbol: "pencil", help: "编辑订阅", action: onEdit)
                    SubscriptionRowIconButton(symbol: "arrow.clockwise", help: "刷新订阅", action: onRefresh)
                    SubscriptionRowIconButton(
                        symbol: "trash",
                        help: "删除订阅及其节点",
                        destructive: true,
                        action: onDelete
                    )
                }
            }

            if let info = subscription.userInfo {
                quotaBar(info)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(isHovered ? MacPalette.insetFill(scheme).opacity(0.65) : .clear)
        .onHover { isHovered = $0 }
    }

    private func quotaBar(_ info: SubscriptionUserInfo) -> some View {
        let fraction = info.usageFraction
        let isExpired = info.isExpired()
        let barTint: Color = if isExpired || (fraction ?? 0) >= 0.95 {
            MacPalette.danger(scheme)
        } else if (fraction ?? 0) >= 0.80 {
            MacPalette.warning(scheme)
        } else {
            MacPalette.brand(scheme)
        }

        return VStack(alignment: .leading, spacing: 5) {
            if let fraction {
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(MacPalette.subtleFill(scheme))
                        Capsule()
                            .fill(barTint)
                            .frame(width: max(3, proxy.size.width * CGFloat(min(max(fraction, 0), 1))))
                    }
                }
                .frame(height: 5)
            }

            HStack(spacing: 10) {
                if info.hasQuota {
                    let used = ByteRateFormatter.formatDecimalBytes(info.usedBytes)
                    let total = ByteRateFormatter.formatDecimalBytes(info.total)
                    Text(verbatim: "已用 \(used) / \(total)")
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                } else if info.usedBytes > 0 {
                    Text(verbatim: "已用 \(ByteRateFormatter.formatDecimalBytes(info.usedBytes))")
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                }
                Spacer()
                if let expiryText = formatExpiry(info) {
                    Text(verbatim: expiryText)
                        .foregroundStyle(isExpired ? MacPalette.danger(scheme) : MacPalette.tertiaryText(scheme))
                }
            }
            .font(.system(size: 11).monospacedDigit())
        }
    }

    private func formatExpiry(_ info: SubscriptionUserInfo) -> String? {
        guard let expire = info.expire else { return nil }
        let dateStr = expire.formatted(date: .numeric, time: .omitted)
        if info.isExpired() {
            return "已过期（\(dateStr)）"
        }
        if let days = info.daysUntilExpiry() {
            if days == 0 {
                return "今日到期"
            }
            if days <= 30 {
                return "剩余 \(String(days)) 天（\(dateStr)）"
            }
        }
        return "到期 \(dateStr)"
    }
}

private struct SubscriptionNodeRow: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let node: TsubasaNode
    let delayMS: Int?
    let isTesting: Bool
    let lookSummary: String?
    let onToggleEnabled: (Bool) -> Void
    let onTestDelay: (@MainActor () -> Void)?
    let onCopyShareURI: () -> Void
    let onShowQRCode: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        let serverLine = if let lookSummary, !lookSummary.isEmpty {
            "\(lookSummary) · \(node.server)"
        } else {
            node.server
        }

        HStack(spacing: 10) {
            MacCheckbox(isOn: node.enabled, label: "启用 \(node.name)", onToggle: onToggleEnabled)

            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(node.name)
                        .font(.system(size: 13, weight: .medium))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .lineLimit(1)
                    TsubasaXCapabilityBadge(node.transport.uppercased(), tint: MacPalette.brand(scheme))
                    if node.subscriptionID != nil {
                        TsubasaXCapabilityBadge("订阅", tint: .secondary)
                    }
                }
                Text(verbatim: serverLine)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .opacity(node.enabled ? 1 : 0.6)

            Spacer(minLength: 10)

            PolicyDelayText(
                member: node.name,
                delayMS: delayMS,
                isTesting: isTesting,
                onTap: onTestDelay
            )

            HStack(spacing: 2) {
                SubscriptionRowIconButton(symbol: "link", help: "复制分享链接", action: onCopyShareURI)
                SubscriptionRowIconButton(symbol: "qrcode", help: "显示节点二维码", action: onShowQRCode)
                MacSmallButton(title: "编辑", action: onEdit)
                    .padding(.horizontal, 2)
                SubscriptionRowIconButton(
                    symbol: "trash",
                    help: "删除节点",
                    destructive: true,
                    action: onDelete
                )
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(isHovered ? MacPalette.insetFill(scheme).opacity(0.65) : .clear)
        .onHover { isHovered = $0 }
    }
}

private struct SubscriptionRowIconButton: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let symbol: String
    let help: String
    var destructive = false
    let action: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let tint = destructive ? MacPalette.danger(scheme) : MacPalette.secondaryText(scheme)
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(isHovered && !destructive ? MacPalette.primaryText(scheme) : tint)
                .frame(width: 24, height: 24)
                .background(
                    isHovered
                        ? (destructive ? MacPalette.danger(scheme).opacity(0.12) : MacPalette.subtleFill(scheme))
                        : .clear,
                    in: shape
                )
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .help(help)
        .accessibilityLabel(help)
    }
}
