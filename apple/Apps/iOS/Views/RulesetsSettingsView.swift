import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct RulesetsSettingsView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var showAddCustomSheet = false
    @State private var editingCustomRuleSet: CustomRuleSetConfig?
    @State private var pendingDeletion: CustomRuleSetConfig?

    private var builtinRecords: [RulesetRecord] {
        appState.rulesets.filter { CustomRuleSetConfig.builtinTags.contains($0.tag) }
    }

    private var recordsByTag: [String: RulesetRecord] {
        Dictionary(uniqueKeysWithValues: appState.rulesets.map { ($0.tag, $0) })
    }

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
                        Text(appState.isUpdatingRulesets ? "正在更新…" : "立即更新全部")
                        Spacer()
                        if appState.isUpdatingRulesets {
                            ProgressView()
                        }
                    }
                }
                .disabled(appState.isUpdatingRulesets)
            }

            customRuleSetsSection

            Section {
                ForEach(builtinRecords) { rec in
                    rulesetRow(rec)
                }
            } header: {
                HStack {
                    Text("内置规则集")
                    Spacer()
                    Text(ByteRateFormatter.formatDecimalBytes(appState.rulesetCachedBytes))
                        .font(.caption2.monospacedDigit())
                }
            }
        }
        .navigationTitle("规则集")
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button {
                    showAddCustomSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("添加自定义规则集")
            }
        }
        .sheet(isPresented: $showAddCustomSheet) {
            CustomRuleSetEditorSheet(existing: nil).environment(appState)
        }
        .sheet(item: $editingCustomRuleSet) { item in
            CustomRuleSetEditorSheet(existing: item).environment(appState)
        }
        .confirmationDialog(
            "删除自定义规则集？",
            isPresented: deletionBinding,
            titleVisibility: .visible,
            presenting: pendingDeletion
        ) { item in
            Button("删除“\(item.tag)”并清理缓存", role: .destructive) {
                let targetID = item.id
                pendingDeletion = nil
                Task { await appState.deleteCustomRuleSet(id: targetID) }
            }
            Button("取消", role: .cancel) { pendingDeletion = nil }
        }
    }

    private var customRuleSetsSection: some View {
        Section {
            if appState.config.customRuleSets.isEmpty {
                Button {
                    showAddCustomSheet = true
                } label: {
                    Label("添加自定义远程规则集（.srs / JSON）", systemImage: "plus.circle")
                }
            } else {
                ForEach(appState.config.customRuleSets) { item in
                    customRuleSetRow(item, record: recordsByTag[item.tag])
                }
            }
        } header: {
            Text("自定义远程规则集 · \(appState.config.customRuleSets.count)")
        }
    }

    private func customRuleSetRow(_ item: CustomRuleSetConfig, record: RulesetRecord?) -> some View {
        let updatedAt = record?.updatedAt ?? .distantPast
        let isDownloaded = (record?.size ?? 0) > 0 && updatedAt > Date(timeIntervalSince1970: 0)
        let hasError = !(record?.lastError ?? "").isEmpty
        let actionTitle = OutboundDisplayName.ruleActionTitle(reject: item.reject, outbound: item.outbound)
        let detailText = customSubtitle(item: item, record: record, isDownloaded: isDownloaded)

        return HStack(spacing: TsubasaXSpacing.sm) {
            Button {
                editingCustomRuleSet = item
            } label: {
                HStack(spacing: TsubasaXSpacing.sm) {
                    Image(systemName: statusSymbol(isDownloaded: isDownloaded, hasError: hasError))
                        .foregroundStyle(statusColor(isDownloaded: isDownloaded, hasError: hasError))
                        .font(.subheadline.weight(.semibold))
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(item.tag)
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(item.enabled ? Color.primary : Color.secondary)
                        Text("\(actionTitle) · \(detailText)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        if let err = record?.lastError, !err.isEmpty {
                            Text(err)
                                .font(.caption2)
                                .foregroundStyle(TsubasaXPalette.warning(for: colorScheme))
                                .lineLimit(2)
                        }
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Toggle("启用规则集 \(item.tag)", isOn: customEnabledBinding(for: item))
                .labelsHidden()
        }
        .swipeActions(edge: .leading, allowsFullSwipe: false) {
            Button("同步") {
                Task { await appState.syncCustomRuleSet(id: item.id) }
            }
            .tint(TsubasaXPalette.brand(for: colorScheme))
        }
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button("删除", role: .destructive) {
                pendingDeletion = item
            }
            if appState.rulesetBackupTags.contains(item.tag) {
                Button("回滚") {
                    _ = appState.rollbackRuleset(tag: item.tag)
                }
                .tint(TsubasaXPalette.warning(for: colorScheme))
            }
        }
        .contextMenu {
            Button("立即同步", systemImage: "arrow.triangle.2.circlepath") {
                Task { await appState.syncCustomRuleSet(id: item.id) }
            }
            Button("编辑", systemImage: "pencil") {
                editingCustomRuleSet = item
            }
            if appState.rulesetBackupTags.contains(item.tag) {
                Button("回滚至上一版本", systemImage: "arrow.uturn.backward") {
                    _ = appState.rollbackRuleset(tag: item.tag)
                }
            }
            Divider()
            Button("删除", systemImage: "trash", role: .destructive) {
                pendingDeletion = item
            }
        }
    }

    private func customSubtitle(item: CustomRuleSetConfig, record: RulesetRecord?, isDownloaded: Bool) -> String {
        guard isDownloaded, let record else {
            return "\(item.format.displayTitle) · 待同步"
        }
        let size = ByteRateFormatter.formatDecimalBytes(UInt64(max(0, record.size)))
        return "\(item.format.displayTitle) · \(size)"
    }

    private func customEnabledBinding(for item: CustomRuleSetConfig) -> Binding<Bool> {
        Binding(
            get: { item.enabled },
            set: { enabled in
                appState.toggleCustomRuleSetEnabled(id: item.id, enabled: enabled)
            }
        )
    }

    private var deletionBinding: Binding<Bool> {
        Binding(
            get: { pendingDeletion != nil },
            set: { presented in
                if !presented {
                    pendingDeletion = nil
                }
            }
        )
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
