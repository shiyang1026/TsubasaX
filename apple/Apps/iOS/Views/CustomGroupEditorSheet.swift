import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct CustomGroupEditorSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    let existing: CustomGroupConfig?

    @State private var tag: String
    @State private var groupType: CustomGroupType
    @State private var selectedMembers: Set<String>
    @State private var interruptConnections: Bool
    @State private var errorMessage: String?

    init(existing: CustomGroupConfig?) {
        self.existing = existing
        _tag = State(initialValue: existing?.tag ?? "")
        _groupType = State(initialValue: existing?.groupType ?? .selector)
        _selectedMembers = State(initialValue: Set(existing?.outbounds ?? []))
        _interruptConnections = State(initialValue: existing?.interruptExistConnections ?? false)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("策略组定义") {
                    TextField("策略组名称（例如 流媒体 / 日本专线）", text: $tag)
                    Picker("策略类型", selection: $groupType) {
                        Text("手动选择").tag(CustomGroupType.selector)
                        Text("自动测速").tag(CustomGroupType.urltest)
                        Text("故障转移").tag(CustomGroupType.fallback)
                        Text("负载均衡").tag(CustomGroupType.loadbalance)
                    }
                    Toggle("切换时断开旧连接", isOn: $interruptConnections)
                }

                Section("包含成员（已选 \(selectedMembers.count)）") {
                    ForEach(candidateMembers, id: \.self) { member in
                        Button {
                            if selectedMembers.contains(member) {
                                selectedMembers.remove(member)
                            } else {
                                selectedMembers.insert(member)
                            }
                        } label: {
                            HStack {
                                Text(OutboundDisplayName.displayName(for: member))
                                    .foregroundStyle(.primary)
                                Spacer()
                                if selectedMembers.contains(member) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(Color.accentColor)
                                        .fontWeight(.semibold)
                                }
                            }
                        }
                    }
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .navigationTitle(existing == nil ? "新建自定义策略组" : "编辑自定义策略组")
            .navigationBarTitleDisplayMode(.inline)
            .onAppear {
                selectedMembers = selectedMembers.intersection(candidateMembers)
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "创建" : "保存") { saveGroup() }
                        .disabled(
                            tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || selectedMembers.isEmpty
                        )
                }
            }
        }
    }

    private var candidateMembers: [String] {
        var list = appState.config.activeNodes.map(\.name)
        if !list.isEmpty {
            list.insert(contentsOf: [TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback], at: 0)
        }
        list.append(TsubasaXConstants.outboundDirect)
        return list
    }

    private func saveGroup() {
        let trimmed = tag.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "策略组名称不能为空"
            return
        }
        let otherGroupTags = appState.config.customGroups
            .filter { $0.id != existing?.id }
            .map(\.tag)
        let existingTags = Set(otherGroupTags)
            .union(appState.config.nodes.map(\.name))
            .union(TsubasaXConstants.reservedOutboundTags)
        guard !existingTags.contains(trimmed) else {
            errorMessage = "策略组名称与现有节点或内置策略组冲突"
            return
        }
        let ordered = candidateMembers.filter { selectedMembers.contains($0) }
        guard !ordered.isEmpty else {
            errorMessage = "请至少选择一个有效成员"
            return
        }
        let group = CustomGroupConfig(
            id: existing?.id ?? UUID(),
            tag: trimmed,
            groupType: groupType,
            outbounds: ordered,
            defaultMember: groupType == .selector ? ordered.first : nil,
            interval: groupType == .selector ? nil : "5m",
            toleranceMS: groupType == .urltest ? 50 : nil,
            strategy: groupType == .loadbalance ? "round-robin" : nil,
            interruptExistConnections: interruptConnections
        )
        if existing == nil {
            appState.addCustomGroup(group)
        } else {
            appState.updateCustomGroup(group)
        }
        dismiss()
    }
}
