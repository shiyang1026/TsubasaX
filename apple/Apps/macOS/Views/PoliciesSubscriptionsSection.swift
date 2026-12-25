import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct PoliciesSubscriptionsSection: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    let onAddSubscription: () -> Void
    let onNewNode: () -> Void
    let onEditNode: (TsubasaNode) -> Void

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

    private func subscriptionRow(_ sub: SubscriptionSource) -> some View {
        HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(sub.name)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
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
            Spacer(minLength: 12)
            Text("\(sub.nodeCount) 节点")
                .font(.system(size: 11.5).monospacedDigit())
                .foregroundStyle(MacPalette.secondaryText(scheme))
            rowIconButton("arrow.clockwise", help: "刷新订阅") {
                Task { await appState.refreshSubscription(id: sub.id) }
            }
            rowIconButton("trash", help: "删除订阅及其节点", destructive: true) {
                Task { await appState.deleteSubscription(id: sub.id) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func nodeRow(_ node: TsubasaNode) -> some View {
        HStack(spacing: 12) {
            MacCheckbox(isOn: node.enabled, label: "启用 \(node.name)") { enabled in
                var updated = node
                updated.enabled = enabled
                Task { await appState.saveManualNode(updated, password: "", viaPassword: "") }
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(node.name)
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("\(node.transport.uppercased()) · \(node.server)")
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
            }
            .opacity(node.enabled ? 1 : 0.6)
            Spacer(minLength: 12)
            if node.subscriptionID != nil {
                Text("订阅")
                    .font(.system(size: 10.5, weight: .medium))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
            MacSmallButton(title: "编辑") { onEditNode(node) }
            rowIconButton("trash", help: "删除节点", destructive: true) {
                Task { await appState.deleteNode(id: node.id) }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    private func rowIconButton(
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
