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
                        subscriptionRow(sub)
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
                        nodeRow(node)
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
        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 8) {
                Text(title)
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("\(count) 项")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                Spacer()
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
}

private extension PoliciesSubscriptionsSection {
    func subscriptionRow(_ sub: SubscriptionSource) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(sub.name)
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                        Text(sub.cadence.desktopTitle)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background(MacPalette.subtleFill(scheme), in: Capsule())
                        if !sub.enabled {
                            Text("已停用")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(MacPalette.warning(scheme))
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(MacPalette.warning(scheme).opacity(0.14), in: Capsule())
                        }
                        if let err = sub.lastError, !err.isEmpty {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 11))
                                .foregroundStyle(MacPalette.warning(scheme))
                                .help(err)
                        }
                    }
                    Text(TsubasaXLogging.redactText(sub.url))
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                .opacity(sub.enabled ? 1 : 0.65)
                Spacer(minLength: 12)
                Text("\(sub.nodeCount) 节点")
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                rowIconButton("pencil", help: "编辑订阅") {
                    onEditSubscription(sub)
                }
                rowIconButton("arrow.clockwise", help: "刷新订阅") {
                    Task { await appState.refreshSubscription(id: sub.id) }
                }
                rowIconButton("trash", help: "删除订阅及其节点", destructive: true) {
                    Task { await appState.deleteSubscription(id: sub.id) }
                }
            }

            if let info = sub.userInfo {
                subscriptionQuotaRow(info)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    func subscriptionQuotaRow(_ info: SubscriptionUserInfo) -> some View {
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
                            .frame(width: max(3, proxy.size.width * CGFloat(fraction)))
                    }
                }
                .frame(height: 5)
            }

            HStack(spacing: 10) {
                if info.hasQuota {
                    let used = ByteRateFormatter.formatBytes(info.usedBytes)
                    let total = ByteRateFormatter.formatBytes(info.total)
                    Text("已用 \(used) / \(total)")
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                } else if info.usedBytes > 0 {
                    Text("已用 \(ByteRateFormatter.formatBytes(info.usedBytes))")
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                }
                Spacer()
                if let expiryText = formatExpiry(info) {
                    Text(expiryText)
                        .foregroundStyle(isExpired ? MacPalette.danger(scheme) : MacPalette.tertiaryText(scheme))
                }
            }
            .font(.system(size: 11).monospacedDigit())
        }
    }

    func formatExpiry(_ info: SubscriptionUserInfo) -> String? {
        guard let expire = info.expire else { return nil }
        if info.isExpired() {
            return "已过期（\(expire.formatted(date: .numeric, time: .omitted))）"
        }
        if let days = info.daysUntilExpiry() {
            if days == 0 {
                return "今日到期"
            }
            if days <= 30 {
                return "剩余 \(days) 天（\(expire.formatted(date: .numeric, time: .omitted))）"
            }
        }
        return "到期 \(expire.formatted(date: .numeric, time: .omitted))"
    }

    func nodeRow(_ node: TsubasaNode) -> some View {
        let delay = appState.nodeDelays[node.name].flatMap(\.self)
        let isTesting = appState.testingNodes.contains(node.name)
        let lookSummary = AppStrings.nodeLookSummary(
            look: node.look,
            sni: node.sni,
            language: appState.config.settings.language
        )
        let subtitleText = if let lookSummary {
            "\(node.transport.uppercased()) · \(lookSummary) · \(node.server)"
        } else {
            "\(node.transport.uppercased()) · \(node.server)"
        }
        return HStack(spacing: 10) {
            MacCheckbox(isOn: node.enabled, label: "启用 \(node.name)") { enabled in
                var updated = node
                updated.enabled = enabled
                let snapshot = updated
                let state = appState
                Task { @MainActor in await state.saveManualNode(snapshot, password: "", viaPassword: "") }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(node.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text(subtitleText)
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
            }
            .opacity(node.enabled ? 1 : 0.6)
            Spacer(minLength: 10)
            if node.subscriptionID != nil {
                Text("订阅")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
            PolicyDelayText(
                member: node.name,
                delayMS: delay,
                isTesting: isTesting,
                onTap: delayTapAction(for: node)
            )
            rowIconButton("link", help: "复制分享链接") {
                appState.copyNodeShareURI(node)
            }
            rowIconButton("qrcode", help: "显示节点二维码") {
                onShowQRCode(node)
            }
            MacSmallButton(title: "编辑") { onEditNode(node) }
            rowIconButton("trash", help: "删除节点", destructive: true) {
                Task { await appState.deleteNode(id: node.id) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    func delayTapAction(for node: TsubasaNode) -> (@MainActor () -> Void)? {
        guard node.enabled else { return nil }
        let state = appState
        let name = node.name
        return { Task { @MainActor in await state.testSingleNodeDelay(name: name) } }
    }

    func rowIconButton(
        _ symbol: String,
        help: String,
        destructive: Bool = false,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: symbol)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(destructive ? MacPalette.danger(scheme) : MacPalette.secondaryText(scheme))
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(MacPressableStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}
