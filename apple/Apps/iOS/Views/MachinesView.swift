import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

enum IOSMachineSheet: Identifiable {
    case create
    case ownerKey(MeshCreateResponse)
    case join
    case invite
    case exitConfig(exitName: String, existing: MeshExitConfig?, relayCandidates: [MeshNodeView])

    var id: String {
        switch self {
        case .create: return "create"
        case let .ownerKey(res): return "ownerKey-\(res.network)"
        case .join: return "join"
        case .invite: return "invite"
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
                    ToolbarItemGroup(placement: .topBarTrailing) {
                        Button {
                            activeSheet = .invite
                        } label: {
                            Image(systemName: "person.badge.plus")
                        }
                        .accessibilityLabel("邀请新设备")

                        Button {
                            activeSheet = .join
                        } label: {
                            Image(systemName: "qrcode.viewfinder")
                        }
                        .accessibilityLabel("扫码或粘贴加入")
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
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "desktopcomputer.and.iphone")
                .font(.system(size: 40, weight: .light))
                .foregroundStyle(.secondary)
            VStack(spacing: 6) {
                Text("私有设备组网")
                    .font(.title3.weight(.semibold))
                Text("将自有设备组成点对点私有网络，直接访问内网服务或按需使用远端出口。")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .padding(.horizontal, 28)
            }
            VStack(spacing: 10) {
                Button {
                    activeSheet = .create
                } label: {
                    Text("创建网络")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.borderedProminent)
                .controlSize(.large)

                Button {
                    activeSheet = .join
                } label: {
                    Text("扫码或粘贴加入")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.large)
            }
            .padding(.horizontal, 28)
            Spacer()
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private var joinedList: some View {
        List {
            if let primary = appState.meshStatus?.primary {
                Section("我的设备") {
                    ForEach(primary.nodes) { node in
                        NavigationLink {
                            MachineDetailView(instance: primary, node: node)
                                .environment(appState)
                        } label: {
                            machineRow(node: node, instance: primary)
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

            if let shares = appState.meshStatus?.shares, !shares.isEmpty {
                Section("收到的临时分享") {
                    ForEach(shares) { share in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(share.nodes.map(\.internalHostname).joined(separator: ", "))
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
            }

            Section("组网连接") {
                Toggle("无服务器穿透", isOn: dhtBinding)
                Text(AppStrings.text(.meshDHTMemoryHint, language: appState.config.settings.language))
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

    private var dhtBinding: Binding<Bool> {
        Binding(
            get: { appState.config.settings.mesh.enableDHT },
            set: { appState.setMeshEnableDHT($0) }
        )
    }

    private func machineRow(node: MeshNodeView, instance: MeshInstanceView) -> some View {
        let isOnline = instance.isNodeOnline(node)
        let dotColor = isOnline ? TsubasaXPalette.connected(for: colorScheme) : Color.secondary.opacity(0.45)
        return HStack(spacing: 10) {
            Circle()
                .fill(dotColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 8) {
                    Text(node.internalHostname)
                        .font(.subheadline.weight(.medium).monospaced())
                        .lineLimit(1)
                    Spacer(minLength: 6)
                    Text(instance.pathSummary(for: node))
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                HStack(spacing: 8) {
                    Text(node.inside.isEmpty ? "分配中" : node.inside)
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
    private func sheetView(for sheet: IOSMachineSheet) -> some View {
        switch sheet {
        case .create:
            IOSMeshCreateSheet { created in
                activeSheet = .ownerKey(created)
            }
            .environment(appState)
        case let .ownerKey(created):
            IOSMeshOwnerKeySheet(created: created)
                .environment(appState)
        case .join:
            IOSMeshJoinSheet()
                .environment(appState)
        case .invite:
            IOSMeshInviteSheet()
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
