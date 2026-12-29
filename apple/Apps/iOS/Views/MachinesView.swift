import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

enum IOSMachineSheet: Identifiable {
    case create
    case ownerKey(MeshCreateResponse)
    case join
    case invite(initialServerRole: Bool)
    case exitConfig(exitName: String, existing: MeshExitConfig?, relayCandidates: [MeshNodeView])

    var id: String {
        switch self {
        case .create: return "create"
        case let .ownerKey(res): return "ownerKey-\(res.network)"
        case .join: return "join"
        case let .invite(serverRole): return "invite-\(serverRole)"
        case let .exitConfig(exitName, existing, _):
            return "exit-\(existing?.id.uuidString ?? exitName)"
        }
    }
}

struct MachinesView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @State private var activeSheet: IOSMachineSheet?
    @State private var confirmLeavePrimary = false

    private var hasJoinedNetwork: Bool {
        appState.meshStatus?.hasJoinedAnyNetwork ?? false
    }

    var body: some View {
        let lang = appState.config.settings.language
        NavigationStack {
            Group {
                if hasJoinedNetwork {
                    joinedList
                } else {
                    unjoinedOnboarding
                }
            }
            .navigationTitle("设备")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                if hasJoinedNetwork {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button {
                            activeSheet = .invite(initialServerRole: false)
                        } label: {
                            Label(AppStrings.text(.meshAddDevice, language: lang), systemImage: "plus")
                                .labelStyle(.titleAndIcon)
                        }
                    }
                }
            }
            .refreshable {
                await appState.refreshMeshStatus()
            }
            .task {
                if appState.isTunnelActive, appState.config.settings.mesh.enabled {
                    await appState.refreshMeshStatus(silent: true)
                }
            }
            .sheet(item: $activeSheet) { sheet in
                sheetView(for: sheet)
            }
            .confirmationDialog("退出当前设备网络？", isPresented: $confirmLeavePrimary, titleVisibility: .visible) {
                Button("确认退出", role: .destructive) {
                    Task { await appState.leaveMesh(id: nil) }
                }
                Button("取消", role: .cancel) {}
            } message: {
                Text("退出后将断开全部组网连接并清除已关联的出口。")
            }
        }
    }

    private var unjoinedOnboarding: some View {
        let lang = appState.config.settings.language
        return ScrollView {
            VStack(spacing: 22) {
                Image(systemName: "laptopcomputer.and.iphone")
                    .font(.system(size: 40, weight: .light))
                    .foregroundStyle(.secondary)
                    .padding(.top, 28)

                VStack(spacing: 6) {
                    Text(AppStrings.text(.meshTitle, language: lang))
                        .font(.title3.weight(.semibold))
                    Text("将自有设备组成点对点私有网络，直接访问内网服务或按需使用远端出口。")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }

                VStack(alignment: .leading, spacing: 10) {
                    onboardingStepRow(number: "1", text: AppStrings.text(.meshOnboardingStep1, language: lang))
                    onboardingStepRow(number: "2", text: AppStrings.text(.meshOnboardingStep2, language: lang))
                    onboardingStepRow(number: "3", text: AppStrings.text(.meshOnboardingStep3, language: lang))
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.08), in: RoundedRectangle(cornerRadius: 12, style: .continuous))

                VStack(spacing: 10) {
                    Button {
                        activeSheet = .create
                    } label: {
                        Text(AppStrings.text(.meshCreateFirstDevice, language: lang))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.large)

                    Button {
                        activeSheet = .join
                    } label: {
                        Text(AppStrings.text(.meshJoinExistingNetwork, language: lang))
                            .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.large)
                }
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 28)
        }
    }

    private func onboardingStepRow(number: String, text: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Text(number)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.white)
                .frame(width: 20, height: 20)
                .background(Color.accentColor, in: Circle())
            Text(text)
                .font(.footnote)
                .foregroundStyle(.primary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var joinedList: some View {
        let lang = appState.config.settings.language
        return List {
            if let primary = appState.meshStatus?.primary {
                diagnosticSection(for: primary, language: lang)

                Section("我的设备") {
                    ForEach(primary.nodes) { node in
                        NavigationLink {
                            MachineDetailView(instance: primary, node: node)
                                .environment(appState)
                        } label: {
                            machineRow(node: node, instance: primary, language: lang)
                        }
                    }
                }
            }

            if !appState.config.settings.mesh.exits.isEmpty {
                Section("已添加的出口") {
                    ForEach(appState.config.settings.mesh.exits) { exit in
                        let relayCandidates = appState.meshRelayCandidates(forExitName: exit.exitNode)
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(exit.tag)
                                    .font(.body)
                                Text(exit.routeSummary)
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            if !relayCandidates.isEmpty {
                                Button("路径") {
                                    activeSheet = .exitConfig(
                                        exitName: exit.exitNode,
                                        existing: exit,
                                        relayCandidates: relayCandidates
                                    )
                                }
                                .buttonStyle(.borderless)
                                .font(.caption)
                            }
                        }
                        .swipeActions(edge: .trailing) {
                            Button("移除", role: .destructive) {
                                appState.removeMeshExit(id: exit.id)
                            }
                        }
                    }
                }
            }

            Section("临时分享") {
                if let shares = appState.meshStatus?.shares, !shares.isEmpty {
                    ForEach(shares) { share in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(share.nodes.map { $0.displayTitle(language: lang) }.joined(separator: ", "))
                                .font(.subheadline.monospaced())
                                .lineLimit(1)
                            Text("24 小时临时访问 · \(share.nodes.count) 台设备")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        .swipeActions(edge: .trailing) {
                            Button("移除", role: .destructive) {
                                Task { await appState.leaveMesh(id: share.id) }
                            }
                        }
                    }
                }
                Button {
                    activeSheet = .join
                } label: {
                    Label(AppStrings.text(.meshReceiveShare, language: lang), systemImage: "qrcode.viewfinder")
                }
            }

            Section("组网连接") {
                Toggle("无服务器穿透", isOn: dhtBinding)
                Text(AppStrings.text(.meshDHTMemoryHint, language: lang))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                if appState.meshStatus?.primary != nil {
                    Button("退出当前网络", role: .destructive) {
                        confirmLeavePrimary = true
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
    }
}

private extension MachinesView {
    var dhtBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mesh.enableDHT },
            set: { appState.setMeshEnableDHT($0) }
        )
    }

    @ViewBuilder
    func diagnosticSection(for primary: MeshInstanceView, language: AppLanguage) -> some View {
        let diag = primary.connectivityDiagnostic(enableDHT: appState.config.settings.mesh.enableDHT)
        switch diag {
        case .healthy:
            EmptyView()
        case .needsDHT:
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    TsubasaXInlineNoticeRow(
                        style: .warning,
                        message: AppStrings.text(.meshDiagnosticNeedsDHT, language: language)
                    )
                    Text(AppStrings.text(.meshDHTMemoryHint, language: language))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Button(AppStrings.text(.meshDiagnosticEnableDHT, language: language)) {
                        appState.setMeshEnableDHT(true)
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
            }
        case .suggestPublicAnchor:
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    TsubasaXInlineNoticeRow(
                        style: .info,
                        message: AppStrings.text(.meshDiagnosticSuggestAnchor, language: language)
                    )
                    Button(AppStrings.text(.meshDiagnosticAddServer, language: language)) {
                        activeSheet = .invite(initialServerRole: true)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                .padding(.vertical, 2)
            }
        }
    }

    func machineRow(
        node: MeshNodeView,
        instance: MeshInstanceView,
        language: AppLanguage
    ) -> some View {
        let presence = instance.presenceState(for: node)
        let dotColor: Color = switch presence {
        case .selfDevice, .online:
            TsubasaXPalette.connected(for: colorScheme)
        case .awaitingHandshake:
            TsubasaXPalette.warning(for: colorScheme)
        case .offline:
            Color.secondary.opacity(0.45)
        }
        return HStack(spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(node.displayTitle(language: language))
                        .font(.subheadline.weight(.medium).monospaced())
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(instance.pathSummary(for: node, language: language))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    Text(node.displayAddressSubtitle(presence: presence, language: language))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                    Text(instance.roleSummary(for: node))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    func sheetView(for sheet: IOSMachineSheet) -> some View {
        switch sheet {
        case .create:
            IOSMeshCreateSheet { created in
                activeSheet = .ownerKey(created)
            }
            .environment(appState)
        case let .ownerKey(created):
            IOSMeshOwnerKeySheet(created: created) {
                activeSheet = .invite(initialServerRole: false)
            }
            .environment(appState)
        case .join:
            IOSMeshJoinSheet()
                .environment(appState)
        case let .invite(initialServerRole):
            let canManage = appState.meshStatus?.primary?.canManage ?? true
            IOSMeshInviteSheet(initialServerRole: initialServerRole, canManage: canManage)
                .environment(appState)
        case let .exitConfig(exitName, existing, relayCandidates):
            IOSMeshExitSheet(
                exitName: exitName,
                existing: existing,
                relayCandidates: relayCandidates
            )
            .environment(appState)
        }
    }
}
