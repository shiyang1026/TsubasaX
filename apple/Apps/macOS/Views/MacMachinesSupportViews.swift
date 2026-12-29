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

struct MacMeshOnboardingView: View {
    @Environment(\.colorScheme) private var scheme
    let language: AppLanguage
    let onCreate: () -> Void
    let onJoin: () -> Void

    var body: some View {
        VStack(spacing: 18) {
            Spacer()
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            VStack(spacing: 6) {
                Text(AppStrings.text(.meshTitle, language: language))
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("将自有设备组成点对点私有网络，互访内网服务或按需共享出口。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
            }

            VStack(alignment: .leading, spacing: 8) {
                stepRow(number: "1", text: AppStrings.text(.meshOnboardingStep1, language: language))
                stepRow(number: "2", text: AppStrings.text(.meshOnboardingStep2, language: language))
                stepRow(number: "3", text: AppStrings.text(.meshOnboardingStep3, language: language))
            }
            .padding(14)
            .frame(maxWidth: 440, alignment: .leading)
            .background(
                MacPalette.subtleFill(scheme),
                in: RoundedRectangle(cornerRadius: 10, style: .continuous)
            )

            HStack(spacing: 10) {
                Button(AppStrings.text(.meshCreateFirstDevice, language: language), action: onCreate)
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                Button(AppStrings.text(.meshJoinExistingNetwork, language: language), action: onJoin)
                    .buttonStyle(.bordered)
                    .controlSize(.large)
            }
            Spacer()
        }
        .padding(32)
    }

    private func stepRow(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.system(size: 11, weight: .semibold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 18, height: 18)
                .background(MacPalette.brand(scheme), in: Circle())
            Text(text)
                .font(.system(size: 12))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .fixedSize(horizontal: false, vertical: true)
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

struct MacMeshLocalServicesInlineList: View {
    @Environment(\.colorScheme) private var scheme
    let selfNode: MeshNodeView
    let things: [MeshNodeThing]
    let isLoading: Bool
    let language: AppLanguage
    let onRefresh: () -> Void
    let onCopyURL: (String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(AppStrings.text(.meshLocalServicesTitle, language: language))
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                Spacer()
                Button(isLoading ? "扫描中…" : "刷新端口", action: onRefresh)
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.brand(scheme))
                    .disabled(isLoading)
            }
            Text(AppStrings.text(.meshLocalServicesLoopbackHint, language: language))
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            if things.isEmpty {
                Text("暂未检测到对外监听的非回环端口，启动局域网服务后可点击刷新。")
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
            } else {
                ForEach(things) { thing in
                    let urlText = selfNode.httpServiceURL(port: thing.port)
                    HStack(spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text(thing.displayName)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(MacPalette.primaryText(scheme))
                                .lineLimit(1)
                            Text(urlText)
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(MacPalette.secondaryText(scheme))
                                .lineLimit(1)
                        }
                        Spacer()
                        Button("复制地址") {
                            onCopyURL(urlText)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.mini)
                    }
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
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
