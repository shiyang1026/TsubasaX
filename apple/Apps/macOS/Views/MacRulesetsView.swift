import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacRulesetsView: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    let onAddCustomRuleSet: () -> Void
    let onEditCustomRuleSet: (CustomRuleSetConfig) -> Void

    private let builtinEntries: [(String, String)] = [
        (TsubasaXConstants.rulesetGeositeCN, "中国大陆常用域名直连"),
        (TsubasaXConstants.rulesetGeoIPCN, "中国大陆 IP 段直连"),
        (TsubasaXConstants.rulesetGeositeAI, "海外 AI 服务专线分流"),
    ]

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                builtinSection
                customSection
            }
        }
    }

    private var builtinSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("内置规则集")
                .font(.system(size: 13.5, weight: .semibold))
                .foregroundStyle(MacPalette.primaryText(scheme))
            MacCard(padding: 0, cornerRadius: 14) {
                VStack(spacing: 0) {
                    ForEach(Array(builtinEntries.enumerated()), id: \.element.0) { index, entry in
                        if index > 0 { rowDivider }
                        builtinRow(tag: entry.0, description: entry.1)
                    }
                }
            }
        }
    }

    private var customSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 8) {
                Text("自定义远程规则集")
                    .font(.system(size: 13.5, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("\(appState.config.customRuleSets.count) 项")
                    .font(.system(size: 12).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                Spacer()
                MacSmallButton(title: "添加规则集", systemImage: "plus", action: onAddCustomRuleSet)
            }
            MacCard(padding: 0, cornerRadius: 14) {
                VStack(spacing: 0) {
                    if appState.config.customRuleSets.isEmpty {
                        Text("尚未添加自定义远程规则集，支持 sing-box 原生 .srs 与 JSON source。")
                            .font(.system(size: 12))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .padding(16)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    } else {
                        ForEach(Array(appState.config.customRuleSets.enumerated()), id: \.element.id) { index, item in
                            if index > 0 { rowDivider }
                            customRow(item)
                        }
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

    private func builtinRow(tag: String, description: String) -> some View {
        let record = appState.rulesets.first(where: { $0.tag == tag })
        return HStack(spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text(tag)
                    .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text(description)
                    .font(.system(size: 11.5))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
            }
            Spacer()
            statusMetadata(record: record, errorText: appState.customRulesetErrors[tag])
            MacSmallButton(title: "更新") {
                Task { await appState.updateRulesets(tag: tag) }
            }
            .disabled(!appState.isActive || appState.isUpdatingRulesets)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    private func customRow(_ item: CustomRuleSetConfig) -> some View {
        let record = appState.rulesets.first(where: { $0.tag == item.tag })
        let errorText = appState.customRulesetErrors[item.tag] ?? (record?.lastError.isEmpty == false
            ? record?.lastError
            : nil)
        let actionTitle = item.reject
            ? "拦截"
            : (item.outbound == TsubasaXConstants.outboundDirect ? "直连" : item.outbound)

        return HStack(spacing: 10) {
            MacCheckbox(isOn: item.enabled, label: "启用规则集 \(item.tag)") { enabled in
                var copy = item
                copy.enabled = enabled
                Task { await appState.updateCustomRuleSet(copy) }
            }
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Text(item.tag)
                        .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                    Text(item.format.displayTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(MacPalette.subtleFill(scheme), in: Capsule())
                    Text(actionTitle)
                        .font(.system(size: 10, weight: .medium))
                        .foregroundStyle(item.reject ? MacPalette.danger(scheme) : MacPalette.brand(scheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(
                            (item.reject ? MacPalette.danger(scheme) : MacPalette.brand(scheme)).opacity(0.12),
                            in: Capsule()
                        )
                }
                Text(TsubasaXLogging.redactText(item.url))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            .opacity(item.enabled ? 1 : 0.62)

            Spacer(minLength: 8)
            statusMetadata(record: record, errorText: errorText)

            MacSmallButton(title: "同步") {
                Task { await appState.syncCustomRulesets(tags: [item.tag], includeBuiltin: false) }
            }
            .disabled(!item.enabled || appState.isUpdatingRulesets)

            MacSmallButton(title: "编辑") {
                onEditCustomRuleSet(item)
            }

            Button {
                Task { await appState.deleteCustomRuleSet(id: item.id) }
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(MacPalette.danger(scheme))
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MacPressableStyle())
            .help("删除自定义规则集")
            .accessibilityLabel("删除自定义规则集")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func statusMetadata(record: CoreRulesetRecord?, errorText: String?) -> some View {
        VStack(alignment: .trailing, spacing: 2) {
            if let errorText, !errorText.isEmpty {
                HStack(spacing: 4) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 10.5))
                    Text("同步异常")
                        .font(.system(size: 11, weight: .medium))
                }
                .foregroundStyle(MacPalette.warning(scheme))
                .help(errorText)
            } else if let record {
                Text(ByteRateFormatter.formatBytes(UInt64(max(0, record.size))))
                    .font(.system(size: 11.5).monospacedDigit())
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                Text(record.updatedAt.isEmpty ? "已就绪" : record.updatedAt)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            } else {
                Text("待同步")
                    .font(.system(size: 11.5))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
        }
    }
}
