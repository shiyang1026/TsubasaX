import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct RulesetsSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        Form {
            Section {
                Picker("更新周期", selection: rulesetCadenceBinding) {
                    Text("手动").tag(RulesetCadence.manual)
                    Text("每天").tag(RulesetCadence.daily)
                    Text("每周").tag(RulesetCadence.weekly)
                }

                Button {
                    Task { await appState.updateAllRulesets() }
                } label: {
                    HStack {
                        Text(appState.isUpdatingRulesets ? "正在更新…" : "立即更新")
                        Spacer()
                        if appState.isUpdatingRulesets {
                            ProgressView()
                        }
                    }
                }
                .disabled(appState.isUpdatingRulesets)
            }

            Section {
                ForEach(appState.rulesets) { rec in
                    rulesetRow(rec)
                }
            } header: {
                HStack {
                    Text("规则集")
                    Spacer()
                    Text(ByteRateFormatter.formatDecimalBytes(appState.rulesetCachedBytes))
                        .font(.caption2.monospacedDigit())
                }
            }
        }
        .navigationTitle("规则集")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func rulesetRow(_ rec: RulesetRecord) -> some View {
        let isDownloaded = rec.size > 0 && rec.updatedAt > Date(timeIntervalSince1970: 0)
        let hasError = !(rec.lastError ?? "").isEmpty

        return HStack(spacing: TsubasaXSpacing.sm) {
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
                if let err = rec.lastError, !err.isEmpty {
                    Text(err)
                        .font(.caption2)
                        .foregroundStyle(TsubasaXPalette.warning(for: colorScheme))
                        .lineLimit(2)
                }
            }

            Spacer()

            if isDownloaded {
                Text(rec.updatedAt.formatted(date: .abbreviated, time: .omitted))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if appState.rulesetBackupTags.contains(rec.tag) {
                Button("回滚") {
                    _ = appState.rollbackRuleset(tag: rec.tag)
                }
                .tint(TsubasaXPalette.warning(for: colorScheme))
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
        if hasError { return "exclamationmark.triangle.fill" }
        return isDownloaded ? "checkmark.circle.fill" : "icloud.and.arrow.down"
    }

    private func statusColor(isDownloaded: Bool, hasError: Bool) -> Color {
        if hasError { return TsubasaXPalette.warning(for: colorScheme) }
        return isDownloaded ? TsubasaXPalette.connected(for: colorScheme) : .secondary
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
