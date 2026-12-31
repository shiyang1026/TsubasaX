import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared
import UIKit

struct MachineDetailView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    let instance: MeshInstanceView
    let node: MeshNodeView

    @State private var showShareSheet = false
    @State private var showEditSheet = false
    @State private var showRevokeSheet = false
    @State private var showExitSheet = false
    @State private var showInviteSheet = false
    @State private var copyFeedbackTick = 0

    private var liveNode: MeshNodeView {
        appState.meshStatus?.primary?.nodes.first(where: { $0.id == node.id }) ?? node
    }

    private var isNodeUnavailable: Bool {
        guard let status = appState.meshStatus else { return false }
        guard let primary = status.primary,
              let matched = primary.nodes.first(where: { $0.id == node.id })
        else {
            return true
        }
        return matched.isRevoked
    }

    private var hasPresentedSheet: Bool {
        showShareSheet || showEditSheet || showRevokeSheet || showExitSheet || showInviteSheet
    }

    private var liveInstance: MeshInstanceView {
        appState.meshStatus?.primary ?? instance
    }

    var body: some View {
        let current = liveNode
        let currentInstance = liveInstance
        let lang = appState.config.settings.language
        let presence = currentInstance.presenceState(for: current)
        let isSelf = current.id == currentInstance.selfID
        let existingExit = appState.meshExitConfig(for: current)
        let relayCandidates = currentInstance.relayCandidates(for: current)

        ScrollView {
            VStack(spacing: 14) {
                heroCard(for: current, instance: currentInstance, presence: presence, isSelf: isSelf, language: lang)

                MachineAddressCard(
                    hostname: current.hasSyncedName ? current.internalHostname : nil,
                    hostnameFallback: current.displayTitle(language: lang),
                    insideIP: current.inside.isEmpty ? nil : current.inside,
                    insideFallback: current.displayAddressSubtitle(presence: presence, language: lang),
                    onCopy: { value, label in copyToPasteboard(value, label: label) }
                )

                MachineServicesCard(
                    node: current,
                    things: appState.meshNodeThings[current.name] ?? [],
                    isLoading: appState.loadingMeshThingsNode == current.name,
                    onRefresh: { Task { await appState.loadMeshNodeThings(nodeName: current.name) } },
                    onCopy: { value, label in copyToPasteboard(value, label: label) }
                )

                if !isSelf {
                    MachineRemoteAndExitCard(
                        node: current,
                        language: lang,
                        existingExit: existingExit,
                        relayCandidates: relayCandidates,
                        snapshot: appState.meshRemoteSnapshots[current.name],
                        isLoadingRemote: appState.loadingMeshRemoteNode == current.name,
                        isSwitchingRemote: appState.switchingMeshRemoteNode == current.name,
                        onRefreshRemote: { Task { await appState.loadMeshRemoteOverview(nodeName: current.name) } },
                        onQuickAddExit: {
                            copyFeedbackTick += 1
                            appState.saveMeshExit(exitName: current.name, viaNode: "")
                        },
                        onEditExit: { showExitSheet = true },
                        onRemoveExit: { exitID in appState.removeMeshExit(id: exitID) },
                        onSwitchRemoteOutbound: { group, target in
                            Task {
                                await appState.switchMeshRemoteOutbound(
                                    nodeName: current.name,
                                    group: group,
                                    target: target
                                )
                            }
                        }
                    )
                }

                if !current.behind.isEmpty {
                    behindSubnetsCard(cidrs: current.behind)
                }

                MachineManagementCard(
                    isSelf: isSelf,
                    onShare: { showShareSheet = true },
                    onEdit: { showEditSheet = true },
                    onRevoke: { showRevokeSheet = true }
                )
            }
            .padding(.horizontal, TsubasaXSpacing.lg)
            .padding(.top, TsubasaXSpacing.md)
            .padding(.bottom, 36)
            .tsubasaxReadableWidth()
        }
        .background(TsubasaXPalette.canvasBackground(for: colorScheme).ignoresSafeArea())
        .task(id: current.name) {
            if appState.isTunnelActive, appState.meshNodeThings[current.name] == nil {
                await appState.loadMeshNodeThings(nodeName: current.name)
            }
        }
        .refreshable {
            await appState.refreshMeshStatus(silent: true)
            await appState.loadMeshNodeThings(nodeName: current.name)
            if !isSelf {
                await appState.loadMeshRemoteOverview(nodeName: current.name)
            }
        }
        .sensoryFeedback(.success, trigger: copyFeedbackTick)
        .navigationTitle(current.hasSyncedName ? current.name : current.displayTitle(language: lang))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showShareSheet, onDismiss: dismissIfUnavailable) {
            IOSMeshShareSheet(node: current).environment(appState)
        }
        .sheet(isPresented: $showEditSheet, onDismiss: dismissIfUnavailable) {
            IOSMeshEditNodeSheet(node: current).environment(appState)
        }
        .sheet(isPresented: $showRevokeSheet, onDismiss: dismissIfUnavailable) {
            IOSMeshRevokeSheet(node: current).environment(appState)
        }
        .sheet(isPresented: $showExitSheet, onDismiss: dismissIfUnavailable) {
            IOSMeshExitSheet(exitName: current.name, existing: existingExit, relayCandidates: relayCandidates)
                .environment(appState)
        }
        .sheet(isPresented: $showInviteSheet, onDismiss: dismissIfUnavailable) {
            IOSMeshInviteSheet(initialServerRole: false, canManage: currentInstance.canManage)
                .environment(appState)
        }
        .onChange(of: isNodeUnavailable) { _, unavailable in
            if unavailable, !hasPresentedSheet {
                dismiss()
            }
        }
    }

    private func dismissIfUnavailable() {
        if isNodeUnavailable {
            dismiss()
        }
    }

    private func heroCard(
        for current: MeshNodeView,
        instance: MeshInstanceView,
        presence: MeshNodePresenceState,
        isSelf: Bool,
        language: AppLanguage
    ) -> some View {
        let statusStyle = MachinePresenceVisual.resolve(for: presence, colorScheme: colorScheme)
        let roleBadges = instance.roleSummary(for: current)
            .split(separator: "·")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        let title = current.hasSyncedName ? current.name : current.displayTitle(language: language)
        let subtitle = current.hasSyncedName ? current.internalHostname : nil

        return TsubasaXHeroHeaderCard(
            symbol: current.deviceSymbolName,
            symbolTint: statusStyle.badgeTint,
            symbolStyle: .soft,
            title: title,
            subtitle: subtitle,
            statusTitle: instance.pathSummary(for: current, language: language),
            statusSymbol: statusStyle.symbol,
            statusTint: statusStyle.tint,
            badges: roleBadges
        ) {
            HStack(spacing: 10) {
                if isSelf {
                    TsubasaXHeroActionButton("邀请设备", symbol: "person.badge.plus", prominence: .prominent) {
                        showInviteSheet = true
                    }
                    if current.hasSyncedName {
                        TsubasaXHeroActionButton("复制域名", symbol: "doc.on.doc", prominence: .regular) {
                            copyToPasteboard(current.internalHostname, label: current.internalHostname)
                        }
                    } else {
                        TsubasaXHeroActionButton(
                            "复制 IP",
                            symbol: "number",
                            prominence: .regular,
                            isDisabled: current.inside.isEmpty
                        ) {
                            copyToPasteboard(current.inside, label: current.inside)
                        }
                    }
                } else {
                    TsubasaXHeroActionButton(
                        "复制域名",
                        symbol: "doc.on.doc",
                        prominence: .prominent,
                        isDisabled: !current.hasSyncedName
                    ) {
                        copyToPasteboard(current.internalHostname, label: current.internalHostname)
                    }
                    TsubasaXHeroActionButton(
                        "复制 IP",
                        symbol: "number",
                        prominence: .regular,
                        isDisabled: current.inside.isEmpty
                    ) {
                        copyToPasteboard(current.inside, label: current.inside)
                    }
                }
            }
        }
    }

    private func behindSubnetsCard(cidrs: [String]) -> some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                TsubasaXSectionHeader("后方局域网网段", count: cidrs.count)
                VStack(spacing: 0) {
                    ForEach(Array(cidrs.enumerated()), id: \.element) { idx, cidr in
                        if idx > 0 { Divider() }
                        Button {
                            copyToPasteboard(cidr, label: cidr)
                        } label: {
                            HStack(spacing: TsubasaXSpacing.md) {
                                Text(cidr)
                                    .font(.subheadline.monospaced())
                                    .foregroundStyle(.primary)
                                Spacer(minLength: 8)
                                Image(systemName: "doc.on.doc")
                                    .font(.footnote)
                                    .foregroundStyle(.tertiary)
                            }
                            .frame(minHeight: 42)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                    }
                }
            }
        }
    }

    private func copyToPasteboard(_ value: String, label: String) {
        guard !value.isEmpty else { return }
        UIPasteboard.general.string = value
        copyFeedbackTick += 1
        appState.showToast("已复制 \(label)", style: .success)
    }
}

private struct MachineAddressCard: View {
    let hostname: String?
    let hostnameFallback: String
    let insideIP: String?
    let insideFallback: String
    let onCopy: @MainActor (String, String) -> Void

    var body: some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
                TsubasaXSectionHeader("网络地址")
                VStack(spacing: 0) {
                    addressRow(title: "内网域名", value: hostname, fallback: hostnameFallback)
                    Divider()
                    addressRow(title: "内网 IP", value: insideIP, fallback: insideFallback)
                }
            }
        }
    }

    private func addressRow(title: String, value: String?, fallback: String) -> some View {
        Button {
            if let value { onCopy(value, value) }
        } label: {
            HStack(spacing: TsubasaXSpacing.md) {
                Text(title)
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Text(value ?? fallback)
                    .font(.subheadline.monospaced())
                    .foregroundStyle(value == nil ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)
                if value != nil {
                    Image(systemName: "doc.on.doc")
                        .font(.footnote)
                        .foregroundStyle(.tertiary)
                }
            }
            .frame(minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(value == nil)
        .accessibilityElement(children: .combine)
        .accessibilityHint(value == nil ? "" : "轻点复制\(title)")
    }
}

private struct MachineServicesCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.openURL) private var openURL
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    let node: MeshNodeView
    let things: [MeshNodeThing]
    let isLoading: Bool
    let onRefresh: @MainActor () -> Void
    let onCopy: @MainActor (String, String) -> Void

    @State private var showSystemDaemons = false

    var body: some View {
        let host = node.hasSyncedName ? node.internalHostname : node.inside
        let partitioned = MeshServicePresentation.partition(things, host: host)

        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                TsubasaXSectionHeader(
                    "可用服务端口",
                    count: things.isEmpty ? nil : things.count,
                    actionSymbol: "arrow.clockwise",
                    actionAccessibilityLabel: "刷新可用服务",
                    isLoading: isLoading,
                    action: onRefresh
                )

                if things.isEmpty {
                    Text(isLoading ? "正在扫描此设备开放的端口…" : "暂无已扫描服务，轻点右上角刷新探测开放端口。")
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.vertical, 4)
                } else {
                    if !partitioned.primary.isEmpty {
                        serviceList(partitioned.primary)
                    } else {
                        Text("未发现用户应用端口，仅检测到系统后台端口。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }

                    if !partitioned.systemDaemons.isEmpty {
                        systemDaemonDisclosure(partitioned.systemDaemons)
                    }
                }
            }
        }
    }

    private func serviceList(_ items: [MeshServicePresentation]) -> some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 { Divider() }
                serviceRow(for: item)
            }
        }
    }

    private func serviceRow(for item: MeshServicePresentation) -> some View {
        let copyPayload = item.sshCommand ?? item.endpointAddress
        let copyLabel = item.sshCommand == nil ? "复制地址" : "复制 SSH 命令"
        let copySymbol = item.sshCommand == nil ? "doc.on.doc" : "terminal"

        return TsubasaXServiceRow(
            symbol: item.symbolName,
            symbolTint: categoryTint(item.category),
            title: item.displayTitle,
            portLabel: item.portLabel,
            subtitle: item.subtitle,
            openSymbol: "safari",
            openAccessibilityLabel: "在浏览器中打开",
            onOpen: item.openableURL.map { url in { openURL(url) } },
            copySymbol: copySymbol,
            copyAccessibilityLabel: copyLabel,
            onCopy: { onCopy(copyPayload, copyPayload) }
        )
    }

    private func systemDaemonDisclosure(_ daemons: [MeshServicePresentation]) -> some View {
        let countText = String(daemons.count)
        return VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
            Divider()
            Button {
                let anim: Animation = reduceMotion ? .easeInOut(duration: 0.16) : .spring(duration: 0.28, bounce: 0)
                withAnimation(anim) { showSystemDaemons.toggle() }
            } label: {
                HStack(spacing: TsubasaXSpacing.sm) {
                    Image(systemName: "gearshape")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    Text("系统后台端口 (\(countText))")
                        .font(.footnote.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer(minLength: 8)
                    Image(systemName: "chevron.right")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(showSystemDaemons ? 90 : 0))
                }
                .frame(minHeight: 36)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showSystemDaemons {
                serviceList(daemons)
            }
        }
    }

    private func categoryTint(_ category: MeshServiceCategory) -> Color {
        switch category {
        case .web: return TsubasaXPalette.badgeBlue(for: colorScheme)
        case .ssh: return TsubasaXPalette.badgeGreen(for: colorScheme)
        case .fileShare: return TsubasaXPalette.badgeGold(for: colorScheme)
        case .generic: return TsubasaXPalette.badgeOrange(for: colorScheme)
        case .systemDaemon: return .secondary
        }
    }
}

private struct MachineManagementCard: View {
    @Environment(\.colorScheme) private var colorScheme

    let isSelf: Bool
    let onShare: @MainActor () -> Void
    let onEdit: @MainActor () -> Void
    let onRevoke: @MainActor () -> Void

    var body: some View {
        TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
                TsubasaXSectionHeader("管理与分享")
                VStack(spacing: 0) {
                    actionRow(
                        title: "临时分享 24 小时",
                        symbol: "qrcode",
                        tint: TsubasaXPalette.badgeBlue(for: colorScheme),
                        isDestructive: false,
                        action: onShare
                    )
                    Divider()
                    actionRow(
                        title: "编辑名称、权限与子网",
                        symbol: "slider.horizontal.3",
                        tint: TsubasaXPalette.badgeGold(for: colorScheme),
                        isDestructive: false,
                        action: onEdit
                    )
                    if !isSelf {
                        Divider()
                        actionRow(
                            title: "吊销此设备权限",
                            symbol: "person.fill.xmark",
                            tint: TsubasaXPalette.badgeRed(for: colorScheme),
                            isDestructive: true,
                            action: onRevoke
                        )
                    }
                }
            }
        }
    }

    private func actionRow(
        title: String,
        symbol: String,
        tint: Color,
        isDestructive: Bool,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: TsubasaXSpacing.md) {
                TsubasaXIconBadge(symbol, tint: tint, size: 30, style: .soft)
                Text(title)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(isDestructive ? TsubasaXPalette.danger(for: colorScheme) : .primary)
                Spacer(minLength: 8)
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .frame(minHeight: 46)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
