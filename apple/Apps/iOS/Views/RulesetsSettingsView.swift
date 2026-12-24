import OroDesignSystem
import OroShared
import SwiftUI

struct RulesetsSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Form {
            Section {
                Picker("自动更新周期", selection: rulesetCadenceBinding) {
                    Text("手动").tag(RulesetCadence.manual)
                    Text("每天").tag(RulesetCadence.daily)
                    Text("每周").tag(RulesetCadence.weekly)
                }

                Button {
                    Task { await appState.updateAllRulesets() }
                } label: {
                    HStack {
                        Label(
                            appState.isUpdatingRulesets ? "正在校验并更新规则集…" : "立即更新全部规则集",
                            systemImage: "arrow.triangle.2.circlepath"
                        )
                        Spacer()
                        if appState.isUpdatingRulesets {
                            ProgressView()
                        }
                    }
                }
                .disabled(appState.isUpdatingRulesets)
            } header: {
                Text("更新策略")
            }

            Section {
                if appState.rulesets.isEmpty {
                    Text("规则集正在初始化或尚未下载。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                } else {
                    ForEach(appState.rulesets) { rec in
                        rulesetRow(rec)
                    }
                }
            } header: {
                Text("已配置规则集")
            } footer: {
                let cached = ByteRateFormatter.formatDecimalBytes(appState.rulesetCachedBytes)
                let budget = ByteRateFormatter.formatDecimalBytes(OroConstants.maxRulesetCacheBytes)
                Text("当前规则集缓存占用 \(cached) / \(budget)；左滑已在线更新的规则集可回滚至上一版本。")
            }
        }
        .navigationTitle("内置规则集")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func rulesetRow(_ rec: RulesetRecord) -> some View {
        let isDownloaded = rec.size > 0 && rec.updatedAt > Date(timeIntervalSince1970: 0)
        let hasError = !(rec.lastError ?? "").isEmpty

        return VStack(alignment: .leading, spacing: OroSpacing.xs) {
            HStack(spacing: OroSpacing.sm) {
                Image(systemName: statusSymbol(isDownloaded: isDownloaded, hasError: hasError))
                    .foregroundStyle(statusColor(isDownloaded: isDownloaded, hasError: hasError))
                    .font(.subheadline.weight(.semibold))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 2) {
                    Text(OutboundDisplayName.rulesetDisplayName(for: rec.tag))
                        .font(.subheadline.weight(.medium))
                    Text(subtitle(for: rec, isDownloaded: isDownloaded))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                Spacer()

                if isDownloaded {
                    Text(rec.updatedAt.formatted(date: .abbreviated, time: .omitted))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
            }

            if let err = rec.lastError, !err.isEmpty {
                Text(err)
                    .font(.caption2)
                    .foregroundStyle(OroPalette.warning(for: colorScheme))
                    .lineLimit(2)
            }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if appState.rulesetBackupTags.contains(rec.tag) {
                Button("回滚") {
                    _ = appState.rollbackRuleset(tag: rec.tag)
                }
                .tint(OroPalette.warning(for: colorScheme))
            }
        }
        .contextMenu {
            if appState.rulesetBackupTags.contains(rec.tag) {
                Button("回滚至上一版本", systemImage: "arrow.uturn.backward") {
                    _ = appState.rollbackRuleset(tag: rec.tag)
                }
            }
        }
    }

    private func subtitle(for rec: RulesetRecord, isDownloaded: Bool) -> String {
        guard isDownloaded else { return "待下载" }
        let origin = OutboundDisplayName.rulesetOriginTitle(for: rec.origin)
        let size = ByteRateFormatter.formatDecimalBytes(UInt64(max(0, rec.size)))
        return "\(origin) · \(size)"
    }

    private func statusSymbol(isDownloaded: Bool, hasError: Bool) -> String {
        if hasError {
            return "exclamationmark.triangle.fill"
        }
        return isDownloaded ? "checkmark.circle.fill" : "icloud.and.arrow.down"
    }

    private func statusColor(isDownloaded: Bool, hasError: Bool) -> Color {
        if hasError {
            return OroPalette.warning(for: colorScheme)
        }
        return isDownloaded ? OroPalette.connected(for: colorScheme) : .secondary
    }

    private var rulesetCadenceBinding: Binding<RulesetCadence> {
        Binding(
            get: { appState.config.settings.rulesetCadence },
            set: { val in
                appState.config.settings.rulesetCadence = val
                appState.saveConfig()
            }
        )
    }
}
