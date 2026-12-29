import AppKit
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

enum MacMachineActiveSheet: Identifiable {
    case create
    case join
    case invite(initialServerRole: Bool)
    case ownerKey(MeshCreateResponse)
    case share(MeshNodeView)
    case edit(MeshNodeView)
    case revoke(MeshNodeView)
    case exitConfig(exitName: String, existing: MeshExitConfig?, relayCandidates: [MeshNodeView])

    var id: String {
        switch self {
        case .create: return "create"
        case .join: return "join"
        case let .invite(serverRole): return "invite-\(serverRole)"
        case let .ownerKey(res): return "ownerKey-\(res.network)"
        case let .share(node): return "share-\(node.id)"
        case let .edit(node): return "edit-\(node.id)"
        case let .revoke(node): return "revoke-\(node.id)"
        case let .exitConfig(exitName, existing, _):
            return "exit-\(existing?.id.uuidString ?? exitName)"
        }
    }
}

struct MacMeshPresenceVisual {
    let symbol: String
    let tint: Color
    let badgeTint: Color

    static func resolve(for state: MeshNodePresenceState, scheme: ColorScheme) -> Self {
        switch state {
        case .selfDevice:
            return Self(
                symbol: "checkmark.circle.fill",
                tint: MacPalette.brand(scheme),
                badgeTint: MacPalette.brand(scheme)
            )
        case let .online(rttMS, relayBy, via):
            let isRelayed = (relayBy != nil) || via
            let statusTint = rttMS.map { MacPalette.latency($0, scheme) } ?? MacPalette.connected(scheme)
            return Self(
                symbol: isRelayed ? "arrow.triangle.branch" : "bolt.fill",
                tint: statusTint,
                badgeTint: MacPalette.connected(scheme)
            )
        case .awaitingHandshake:
            return Self(
                symbol: "clock.arrow.circlepath",
                tint: MacPalette.warning(scheme),
                badgeTint: MacPalette.warning(scheme)
            )
        case .offline:
            return Self(
                symbol: "moon.zzz.fill",
                tint: MacPalette.secondaryText(scheme),
                badgeTint: MacPalette.tertiaryText(scheme)
            )
        }
    }
}

enum MacMeshRoleHelper {
    private static let selfAliases: Set<String> = ["本机", "this device", "この端末"]

    static func deduplicatedRoles(
        for node: MeshNodeView,
        in instance: MeshInstanceView,
        statusText: String
    ) -> [String] {
        let normalizedStatus = statusText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isSelf = node.id == instance.selfID
        var seen: Set<String> = []
        var result: [String] = []
        for raw in instance.roleSummary(for: node).split(separator: "·") {
            let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let lower = token.lowercased()
            guard !token.isEmpty, lower != normalizedStatus else { continue }
            if isSelf, selfAliases.contains(lower) { continue }
            if seen.insert(lower).inserted {
                result.append(token)
            }
        }
        return result
    }
}

struct MacMeshOnboardingView: View {
    @Environment(\.colorScheme) private var scheme
    let language: AppLanguage
    let onCreate: () -> Void
    let onJoin: () -> Void

    var body: some View {
        let brand = MacPalette.brand(scheme)
        ScrollView {
            VStack(spacing: 20) {
                VStack(spacing: 12) {
                    TsubasaXIconBadge("laptopcomputer.and.iphone", tint: brand, size: 52, style: .gradient)
                    VStack(spacing: 5) {
                        Text(AppStrings.text(.meshTitle, language: language))
                            .font(.system(size: 18, weight: .semibold))
                            .foregroundStyle(MacPalette.primaryText(scheme))
                        Text("将自有设备组成点对点私有网络，互访内网服务或按需共享出口。")
                            .font(.system(size: 12.5))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .multilineTextAlignment(.center)
                    }
                }

                TsubasaXStepGuideCard(
                    title: "快速开始",
                    accent: brand,
                    steps: [
                        TsubasaXGuideStep(
                            number: 1,
                            title: "创建私有网络",
                            detail: AppStrings.text(.meshOnboardingStep1, language: language),
                            symbol: "plus.circle"
                        ),
                        TsubasaXGuideStep(
                            number: 2,
                            title: "扫码或粘贴邀请码",
                            detail: AppStrings.text(.meshOnboardingStep2, language: language),
                            symbol: "qrcode"
                        ),
                        TsubasaXGuideStep(
                            number: 3,
                            title: "直连服务与远端出口",
                            detail: AppStrings.text(.meshOnboardingStep3, language: language),
                            symbol: "bolt.horizontal.circle"
                        ),
                    ]
                )
                .frame(maxWidth: 460)

                HStack(spacing: 10) {
                    Button(AppStrings.text(.meshCreateFirstDevice, language: language), action: onCreate)
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)

                    Button(AppStrings.text(.meshJoinExistingNetwork, language: language), action: onJoin)
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                }
            }
            .padding(.horizontal, 32)
            .padding(.vertical, 36)
            .frame(maxWidth: .infinity)
        }
    }
}

struct MacMeshDiagnosticBanner: View {
    @Environment(\.colorScheme) private var scheme
    let diagnostic: MeshConnectivityDiagnostic
    let language: AppLanguage
    let isDisabled: Bool
    let onEnableDHT: () -> Void
    let onAddServer: () -> Void

    var body: some View {
        switch diagnostic {
        case .healthy:
            EmptyView()
        case .needsDHT:
            bannerBody(
                icon: "exclamationmark.triangle.fill",
                tint: MacPalette.warning(scheme),
                message: AppStrings.text(.meshDiagnosticNeedsDHT, language: language),
                actionTitle: AppStrings.text(.meshDiagnosticEnableDHT, language: language),
                action: onEnableDHT
            )
        case .suggestPublicAnchor:
            bannerBody(
                icon: "server.rack",
                tint: MacPalette.brand(scheme),
                message: AppStrings.text(.meshDiagnosticSuggestAnchor, language: language),
                actionTitle: AppStrings.text(.meshDiagnosticAddServer, language: language),
                action: onAddServer
            )
        }
    }

    private func bannerBody(
        icon: String,
        tint: Color,
        message: String,
        actionTitle: String,
        action: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 10) {
            Image(systemName: icon)
                .font(.system(size: 13))
                .foregroundStyle(tint)
            Text(message)
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(actionTitle, action: action)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDisabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(tint.opacity(scheme == .dark ? 0.12 : 0.08))
    }
}

struct MacMeshSystemProxyNoticeBar: View {
    @Environment(\.colorScheme) private var scheme
    let language: AppLanguage
    let isDisabled: Bool
    let onSwitchToTUN: () -> Void

    var body: some View {
        HStack(spacing: 10) {
            Image(systemName: "info.circle.fill")
                .font(.system(size: 13))
                .foregroundStyle(MacPalette.warning(scheme))
            Text(AppStrings.text(.meshSystemProxyNotice, language: language))
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 8)
            Button(AppStrings.text(.meshSwitchToTUNAction, language: language), action: onSwitchToTUN)
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(isDisabled)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .background(MacPalette.warning(scheme).opacity(scheme == .dark ? 0.12 : 0.08))
    }
}

struct MacInspectorIconButton: View {
    let systemImage: String
    let tint: Color
    let help: String
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 24, height: 24)
                .contentShape(Rectangle())
        }
        .buttonStyle(MacPressableStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}

struct MacInspectorRefreshControl: View {
    @Environment(\.colorScheme) private var scheme
    let isLoading: Bool
    let help: String
    let action: () -> Void

    var body: some View {
        if isLoading {
            ProgressView()
                .controlSize(.mini)
                .scaleEffect(0.72)
                .frame(width: 22, height: 22)
        } else {
            MacInspectorIconButton(
                systemImage: "arrow.clockwise",
                tint: MacPalette.secondaryText(scheme),
                help: help,
                action: action
            )
        }
    }
}

struct MacMeshServiceListCard: View {
    @Environment(\.colorScheme) private var scheme
    let items: [MeshServicePresentation]
    let onCopy: (String) -> Void

    var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { idx, item in
                if idx > 0 {
                    Rectangle()
                        .fill(MacPalette.separator(scheme))
                        .frame(height: 0.5)
                        .padding(.horizontal, 10)
                }
                serviceRow(for: item)
            }
        }
        .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(MacPalette.separator(scheme), lineWidth: 0.5)
        )
    }

    private func serviceRow(for item: MeshServicePresentation) -> some View {
        let tint = categoryTint(item.category)
        let copyPayload = copyPayload(for: item)
        let copyHelp = item.sshCommand == nil ? "复制 \(copyPayload)" : "复制 SSH 命令（\(copyPayload)）"
        let copySymbol = item.sshCommand == nil ? "doc.on.doc" : "terminal"

        return HStack(spacing: 9) {
            TsubasaXIconBadge(item.symbolName, tint: tint, size: 28, style: .soft)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 5) {
                    Text(item.displayTitle)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .lineLimit(1)
                    portCapsule(item.portLabel, tint: tint)
                }
                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            HStack(spacing: 2) {
                if let url = item.openableURL {
                    MacInspectorIconButton(
                        systemImage: "safari",
                        tint: MacPalette.brand(scheme),
                        help: "在浏览器中打开 \(url.absoluteString)"
                    ) {
                        NSWorkspace.shared.open(url)
                    }
                }
                MacInspectorIconButton(
                    systemImage: copySymbol,
                    tint: MacPalette.secondaryText(scheme),
                    help: copyHelp
                ) {
                    onCopy(copyPayload)
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7.5)
    }

    private func copyPayload(for item: MeshServicePresentation) -> String {
        if let sshCommand = item.sshCommand {
            return sshCommand
        }
        if let openableURL = item.openableURL {
            return openableURL.absoluteString
        }
        return item.endpointAddress
    }

    private func portCapsule(_ label: String, tint: Color) -> some View {
        Text(label)
            .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(
                tint.opacity(scheme == .dark ? 0.20 : 0.11),
                in: Capsule()
            )
            .fixedSize(horizontal: true, vertical: false)
    }

    private func categoryTint(_ category: MeshServiceCategory) -> Color {
        switch category {
        case .web: return TsubasaXPalette.badgeBlue(for: scheme)
        case .ssh: return TsubasaXPalette.badgeGreen(for: scheme)
        case .fileShare: return TsubasaXPalette.badgeGold(for: scheme)
        case .generic: return TsubasaXPalette.badgeOrange(for: scheme)
        case .systemDaemon: return MacPalette.secondaryText(scheme)
        }
    }
}
