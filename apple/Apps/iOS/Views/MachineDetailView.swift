import SwiftUI
import TsubasaXShared
import UIKit

struct MachineDetailView: View {
    @Environment(AppState.self) private var appState
    let instance: MeshInstanceView
    let node: MeshNodeView

    @State private var showShareSheet = false
    @State private var showEditSheet = false
    @State private var showRevokeSheet = false
    @State private var showExitSheet = false

    private var liveNode: MeshNodeView {
        appState.meshStatus?.primary?.nodes.first(where: { $0.id == node.id }) ?? node
    }

    private var liveInstance: MeshInstanceView {
        appState.meshStatus?.primary ?? instance
    }

    var body: some View {
        let current = liveNode
        let currentInstance = liveInstance
        let lang = appState.config.settings.language
        let presence = currentInstance.presenceState(for: current)
        let things = appState.meshNodeThings[current.name] ?? []
        let isLoadingThings = appState.loadingMeshThingsNode == current.name
        let existingExit = appState.meshExitConfig(for: current)
        let relayCandidates = currentInstance.relayCandidates(for: current)

        List {
            Section("设备信息") {
                LabeledContent("内网域名") {
                    Text(current.displayTitle(language: lang))
                        .font(.subheadline.monospaced())
                }
                LabeledContent("内网 IP") {
                    Text(current.displayAddressSubtitle(presence: presence, language: lang))
                        .font(.subheadline.monospaced())
                }
                LabeledContent("连接状态", value: currentInstance.pathSummary(for: current, language: lang))
                LabeledContent("设备角色", value: currentInstance.roleSummary(for: current))

                if current.hasSyncedName {
                    Button {
                        UIPasteboard.general.string = current.internalHostname
                        appState.showToast("已复制 \(current.internalHostname)", style: .success)
                    } label: {
                        Label("复制内网域名", systemImage: "doc.on.doc")
                    }
                }

                if !current.inside.isEmpty {
                    Button {
                        UIPasteboard.general.string = current.inside
                        appState.showToast("已复制 \(current.inside)", style: .success)
                    } label: {
                        Label("复制内网 IP", systemImage: "number")
                    }
                }
            }

            if current.id != currentInstance.selfID, current.isExitCapable {
                Section("代理出口（出站）") {
                    if let existingExit {
                        LabeledContent("出口路径") {
                            Text(existingExit.routeSummary)
                                .font(.caption.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        Text(AppStrings.text(.meshExitSwitchHint, language: lang))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                        if !relayCandidates.isEmpty {
                            Button {
                                showExitSheet = true
                            } label: {
                                Label("修改出口路径", systemImage: "point.topleft.down.curvedto.point.bottomright.up")
                            }
                        }
                        Button(role: .destructive) {
                            appState.removeMeshExit(id: existingExit.id)
                        } label: {
                            Label("移出代理出口列表", systemImage: "minus.circle")
                        }
                    } else if relayCandidates.isEmpty {
                        Button {
                            appState.saveMeshExit(exitName: current.name, viaNode: "")
                        } label: {
                            Label("一键添加为代理出口", systemImage: "plus.circle")
                        }
                        Text(AppStrings.text(.meshExitSwitchHint, language: lang))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Button {
                            showExitSheet = true
                        } label: {
                            Label("添加为代理出口…", systemImage: "plus.circle")
                        }
                        Text(AppStrings.text(.meshExitSwitchHint, language: lang))
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    }
                }
            }

            if current.id != currentInstance.selfID {
                remoteViewSection(for: current)
            }

            Section("远端服务端口") {
                Button {
                    Task { await appState.loadMeshNodeThings(nodeName: current.name) }
                } label: {
                    HStack {
                        Label(isLoadingThings ? "正在扫描服务…" : "刷新可用服务", systemImage: "arrow.clockwise")
                        Spacer()
                        if isLoadingThings {
                            ProgressView()
                        }
                    }
                }
                .disabled(isLoadingThings)

                ForEach(things) { thing in
                    let endpoint = "\(current.internalHostname):\(thing.port)"
                    Button {
                        UIPasteboard.general.string = endpoint
                        appState.showToast("已复制 \(endpoint)", style: .success)
                    } label: {
                        HStack {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(thing.displayName)
                                    .foregroundStyle(.primary)
                                Text(":\(thing.port)")
                                    .font(.caption.monospaced())
                                    .foregroundStyle(.secondary)
                            }
                            Spacer()
                            Image(systemName: "doc.on.doc")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
            }

            if !current.behind.isEmpty {
                Section("后方局域网网段") {
                    ForEach(current.behind, id: \.self) { cidr in
                        Text(cidr)
                            .font(.subheadline.monospaced())
                    }
                }
            }

            Section("分享与管理") {
                Button {
                    showShareSheet = true
                } label: {
                    Label("临时分享此设备（24 小时）", systemImage: "qrcode")
                }

                Button {
                    showEditSheet = true
                } label: {
                    Label("编辑名称、权限与子网", systemImage: "slider.horizontal.3")
                }

                if current.id != currentInstance.selfID {
                    Button(role: .destructive) {
                        showRevokeSheet = true
                    } label: {
                        Label("吊销此设备权限", systemImage: "person.fill.xmark")
                    }
                }
            }
        }
        .listStyle(.insetGrouped)
        .navigationTitle(current.hasSyncedName ? current.name : current.displayTitle(language: lang))
        .navigationBarTitleDisplayMode(.inline)
        .sheet(isPresented: $showShareSheet) {
            IOSMeshShareSheet(node: current).environment(appState)
        }
        .sheet(isPresented: $showEditSheet) {
            IOSMeshEditNodeSheet(node: current).environment(appState)
        }
        .sheet(isPresented: $showRevokeSheet) {
            IOSMeshRevokeSheet(node: current).environment(appState)
        }
        .sheet(isPresented: $showExitSheet) {
            IOSMeshExitSheet(
                exitName: current.name,
                existing: existingExit,
                relayCandidates: relayCandidates
            )
            .environment(appState)
        }
    }
}

private extension MachineDetailView {
    @ViewBuilder
    func remoteViewSection(for node: MeshNodeView) -> some View {
        let snapshot = appState.meshRemoteSnapshots[node.name]
        let isLoading = appState.loadingMeshRemoteNode == node.name
        let isSwitching = appState.switchingMeshRemoteNode == node.name
        let lang = appState.config.settings.language
        Section(AppStrings.text(.meshRemoteSection, language: lang)) {
            Button {
                Task { await appState.loadMeshRemoteOverview(nodeName: node.name) }
            } label: {
                HStack {
                    Label(
                        isLoading ? "正在查询远端状态…" : AppStrings.text(.meshRemoteRefresh, language: lang),
                        systemImage: "antenna.radiowaves.left.and.right"
                    )
                    Spacer()
                    if isLoading {
                        ProgressView()
                    }
                }
            }
            .disabled(isLoading || isSwitching)

            if let snapshot {
                if snapshot.remoteManageDisabled {
                    Text(AppStrings.text(.meshRemoteDisabled, language: lang))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                } else if let serverObs = snapshot.serverObservation {
                    LabeledContent("节点类型", value: "服务端（只读观测）")
                    LabeledContent("在线用户", value: "\(serverObs.usersCount)")
                    LabeledContent("活跃流", value: "\(serverObs.flowsCount)")
                } else if let err = snapshot.errorMessage, snapshot.status == nil {
                    Text(err)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else {
                    if let status = snapshot.status, !status.version.isEmpty {
                        LabeledContent("核心版本", value: status.version)
                    }
                    LabeledContent("活跃连接", value: "\(snapshot.activeConnectionsCount) 条")
                    if let status = snapshot.status, !status.primarySelectedOutbound.isEmpty {
                        LabeledContent("当前出口", value: status.primarySelectedOutbound)
                    }
                    if let selector = snapshot.groups.first(where: { $0.type == "selector" && !$0.all.isEmpty }) {
                        Menu {
                            ForEach(selector.all, id: \.self) { member in
                                Button {
                                    Task {
                                        await appState.switchMeshRemoteOutbound(
                                            nodeName: node.name,
                                            group: selector.tag,
                                            target: member
                                        )
                                    }
                                } label: {
                                    if member == selector.now {
                                        Label(member, systemImage: "checkmark")
                                    } else {
                                        Text(member)
                                    }
                                }
                            }
                        } label: {
                            LabeledContent("切换出口（\(selector.tag)）", value: isSwitching ? "切换中…" : selector.now)
                        }
                        .disabled(isSwitching)
                    }
                }
            }
        }
    }
}
