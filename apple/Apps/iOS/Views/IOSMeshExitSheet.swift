import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct IOSMeshExitSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    let exitName: String
    let existing: MeshExitConfig?
    let relayCandidates: [MeshNodeView]

    @State private var selectedVia: String
    @State private var saveFeedbackTick = 0

    init(exitName: String, existing: MeshExitConfig?, relayCandidates: [MeshNodeView]) {
        self.exitName = exitName
        self.existing = existing
        self.relayCandidates = relayCandidates
        let initialVia = existing?.viaNode.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let validInitial = relayCandidates.contains(where: {
            $0.name.caseInsensitiveCompare(initialVia) == .orderedSame
        }) ? initialVia : ""
        _selectedVia = State(initialValue: validInitial)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("目标出口") {
                    HStack(spacing: 12) {
                        TsubasaXIconBadge(
                            "arrow.up.forward.circle.fill",
                            tint: TsubasaXPalette.badgeBlue(for: colorScheme),
                            size: 32
                        )
                        VStack(alignment: .leading, spacing: 2) {
                            Text(exitName)
                                .font(.body.weight(.semibold))
                            Text("\(exitName).internal")
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 2)
                }

                Section {
                    Picker("路径方式", selection: $selectedVia) {
                        Text("直连").tag("")
                        ForEach(relayCandidates) { candidate in
                            Text("经 \(candidate.name) 中转").tag(candidate.name)
                        }
                    }
                    .pickerStyle(.inline)
                    .labelsHidden()
                } header: {
                    Text("出口路径")
                } footer: {
                    Text(routePreview)
                        .font(.caption.monospaced())
                }
            }
            .sensoryFeedback(.success, trigger: saveFeedbackTick)
            .navigationTitle(existing == nil ? "添加为代理出口" : "修改出口路径")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "添加" : "保存") {
                        saveFeedbackTick += 1
                        appState.saveMeshExit(
                            exitName: exitName,
                            viaNode: selectedVia,
                            existingID: existing?.id
                        )
                        dismiss()
                    }
                    .fontWeight(.semibold)
                }
            }
        }
    }

    private var routePreview: String {
        if selectedVia.isEmpty {
            return "直连 -> \(exitName).internal"
        }
        return "经 \(selectedVia) 中转 -> \(exitName).internal"
    }
}

enum MachinePresenceVisual {
    struct Style {
        let symbol: String
        let tint: Color
        let badgeTint: Color
    }

    static func resolve(for presence: MeshNodePresenceState, colorScheme: ColorScheme) -> Style {
        switch presence {
        case .selfDevice:
            return Style(
                symbol: "checkmark.circle.fill",
                tint: TsubasaXPalette.connected(for: colorScheme),
                badgeTint: TsubasaXPalette.brand(for: colorScheme)
            )
        case let .online(_, relayBy, via):
            let isRelayed = via || (relayBy?.isEmpty == false)
            let tint = isRelayed
                ? TsubasaXPalette.brand(for: colorScheme)
                : TsubasaXPalette.connected(for: colorScheme)
            return Style(
                symbol: isRelayed ? "arrow.triangle.branch" : "bolt.fill",
                tint: tint,
                badgeTint: TsubasaXPalette.brand(for: colorScheme)
            )
        case .awaitingHandshake:
            let tint = TsubasaXPalette.warning(for: colorScheme)
            return Style(symbol: "clock.badge.questionmark", tint: tint, badgeTint: tint)
        case .offline:
            return Style(symbol: "wifi.slash", tint: .secondary, badgeTint: .secondary)
        }
    }
}

struct MachineRemoteAndExitCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let node: MeshNodeView
    let language: AppLanguage
    let existingExit: MeshExitConfig?
    let relayCandidates: [MeshNodeView]
    let snapshot: MeshRemoteNodeSnapshot?
    let isLoadingRemote: Bool
    let isSwitchingRemote: Bool
    let onRefreshRemote: @MainActor () -> Void
    let onQuickAddExit: @MainActor () -> Void
    let onEditExit: @MainActor () -> Void
    let onRemoveExit: @MainActor (UUID) -> Void
    let onSwitchRemoteOutbound: @MainActor (String, String) -> Void

    var body: some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                TsubasaXSectionHeader(
                    "远端控制与出口",
                    actionSymbol: "arrow.clockwise",
                    actionAccessibilityLabel: AppStrings.text(.meshRemoteRefresh, language: language),
                    isLoading: isLoadingRemote,
                    isDisabled: isSwitchingRemote,
                    action: onRefreshRemote
                )

                if node.isExitCapable {
                    exitControlBlock
                    Divider()
                }

                remoteSnapshotBlock
            }
        }
    }

    private var exitControlBlock: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
            if let existingExit {
                HStack(spacing: TsubasaXSpacing.md) {
                    TsubasaXIconBadge(
                        "arrow.up.forward.circle.fill",
                        tint: TsubasaXPalette.connected(for: colorScheme),
                        size: 32,
                        style: .soft
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("已设为代理出口")
                            .font(.subheadline.weight(.semibold))
                        Text(existingExit.routeSummary)
                            .font(.caption.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 8)
                }

                Text(AppStrings.text(.meshExitSwitchHint, language: language))
                    .font(.caption)
                    .foregroundStyle(.secondary)

                HStack(spacing: 10) {
                    if !relayCandidates.isEmpty {
                        TsubasaXHeroActionButton("修改路径", symbol: "arrow.triangle.branch", prominence: .regular) {
                            onEditExit()
                        }
                    }
                    TsubasaXHeroActionButton(
                        "移出出口",
                        symbol: "minus.circle",
                        prominence: .regular,
                        tint: TsubasaXPalette.danger(for: colorScheme)
                    ) {
                        onRemoveExit(existingExit.id)
                    }
                }
            } else {
                HStack(spacing: TsubasaXSpacing.md) {
                    TsubasaXIconBadge(
                        "arrow.up.forward.circle",
                        tint: TsubasaXPalette.brand(for: colorScheme),
                        size: 32,
                        style: .soft
                    )
                    VStack(alignment: .leading, spacing: 2) {
                        Text("支持作为代理出口")
                            .font(.subheadline.weight(.semibold))
                        Text(AppStrings.text(.meshExitSwitchHint, language: language))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 0)
                }

                TsubasaXHeroActionButton(
                    relayCandidates.isEmpty ? "一键设为代理出口" : "设为代理出口…",
                    symbol: "plus.circle.fill",
                    prominence: .prominent
                ) {
                    if relayCandidates.isEmpty {
                        onQuickAddExit()
                    } else {
                        onEditExit()
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var remoteSnapshotBlock: some View {
        if let snapshot {
            if snapshot.remoteManageDisabled {
                TsubasaXInlineNoticeRow(
                    style: .info,
                    message: AppStrings.text(.meshRemoteDisabled, language: language)
                )
            } else if let serverObs = snapshot.serverObservation {
                VStack(spacing: 8) {
                    metricRow(title: "节点类型", value: "服务端（只读观测）")
                    metricRow(title: "在线用户", value: String(serverObs.usersCount))
                    metricRow(title: "活跃流", value: String(serverObs.flowsCount))
                }
            } else if let err = snapshot.errorMessage, snapshot.status == nil {
                TsubasaXInlineNoticeRow(style: .warning, message: err)
            } else {
                VStack(spacing: 8) {
                    if let status = snapshot.status, !status.version.isEmpty {
                        metricRow(title: "核心版本", value: status.version)
                    }
                    metricRow(title: "活跃连接", value: "\(String(snapshot.activeConnectionsCount)) 条")
                    if let status = snapshot.status, !status.primarySelectedOutbound.isEmpty {
                        metricRow(title: "当前出口", value: status.primarySelectedOutbound)
                    }
                    if let selector = snapshot.groups.first(where: { $0.type == "selector" && !$0.all.isEmpty }) {
                        remoteSelectorMenu(selector)
                    }
                }
            }
        } else {
            Text(isLoadingRemote ? "正在查询远端核心状态…" : "轻点右上角刷新以查询远端核心状态与出口策略。")
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }

    private func metricRow(title: String, value: String) -> some View {
        HStack {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
            Spacer(minLength: 8)
            Text(value)
                .font(.subheadline.weight(.medium).monospacedDigit())
                .foregroundStyle(.primary)
        }
    }

    private func remoteSelectorMenu(_ selector: GroupSnapshotInfo) -> some View {
        Menu {
            ForEach(selector.all, id: \.self) { member in
                Button {
                    onSwitchRemoteOutbound(selector.tag, member)
                } label: {
                    if member == selector.now {
                        Label(member, systemImage: "checkmark")
                    } else {
                        Text(member)
                    }
                }
            }
        } label: {
            HStack(spacing: TsubasaXSpacing.sm) {
                Text("切换出口（\(selector.tag)）")
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                if isSwitchingRemote {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Text(selector.now)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(TsubasaXPalette.brand(for: colorScheme))
                        .lineLimit(1)
                    Image(systemName: "chevron.up.chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(TsubasaXPalette.brand(for: colorScheme))
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 10)
            .background(
                TsubasaXPalette.tileSurface(for: colorScheme),
                in: RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
            )
        }
        .disabled(isSwitchingRemote)
        .padding(.top, 2)
    }
}
