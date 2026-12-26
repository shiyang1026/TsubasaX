import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct CustomGroupEditorSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let existing: CustomGroupConfig?

    @State private var tag: String
    @State private var groupType: CustomGroupType
    @State private var selectedMembers: Set<String>
    @State private var interruptConnections: Bool
    @State private var intervalText: String
    @State private var toleranceText: String
    @State private var loadBalanceStrategy: String
    @State private var errorMessage: String?
    @State private var showDeleteConfirm = false

    init(appState: MacAppState, existing: CustomGroupConfig?) {
        self.appState = appState
        self.existing = existing
        _tag = State(initialValue: existing?.tag ?? "")
        _groupType = State(initialValue: existing?.groupType ?? .selector)
        _selectedMembers = State(initialValue: Set(existing?.outbounds ?? []))
        _interruptConnections = State(initialValue: existing?.interruptExistConnections ?? false)
        _intervalText = State(initialValue: existing?.interval ?? "5m")
        _toleranceText = State(initialValue: String(existing?.toleranceMS ?? 50))
        _loadBalanceStrategy = State(initialValue: existing?.strategy ?? "round-robin")
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("策略组定义") {
                    TextField("策略组名称", text: $tag, prompt: Text("例如：流媒体 / 日本专线"))
                    Picker("策略类型", selection: $groupType) {
                        Text("手动选择（Selector）").tag(CustomGroupType.selector)
                        Text("自动测速（URLTest）").tag(CustomGroupType.urltest)
                        Text("故障转移（Fallback）").tag(CustomGroupType.fallback)
                        Text("负载均衡（LoadBalance）").tag(CustomGroupType.loadbalance)
                    }
                    Toggle("切换时断开旧连接", isOn: $interruptConnections)

                    if groupType != .selector {
                        TextField("健康检查周期", text: $intervalText, prompt: Text("5m"))
                    }
                    if groupType == .urltest {
                        TextField("延迟切换容差（ms）", text: $toleranceText, prompt: Text("50"))
                    }
                    if groupType == .loadbalance {
                        Picker("均衡策略", selection: $loadBalanceStrategy) {
                            Text("轮询（round-robin）").tag("round-robin")
                            Text("一致性哈希（consistent-hash）").tag("consistent-hash")
                        }
                    }
                }

                Section("包含成员（已选 \(selectedMembers.count)）") {
                    if candidateMembers.isEmpty {
                        Text("暂无可选节点，请先导入节点。")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(candidateMembers, id: \.self) { member in
                            HStack(spacing: 8) {
                                MacCheckbox(
                                    isOn: selectedMembers.contains(member),
                                    label: OutboundDisplayName.displayName(for: member)
                                ) { checked in
                                    if checked {
                                        selectedMembers.insert(member)
                                    } else {
                                        selectedMembers.remove(member)
                                    }
                                }
                                Text(OutboundDisplayName.displayName(for: member))
                                    .font(.system(size: 12.5))
                                Spacer()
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
            .formStyle(.grouped)

            HStack {
                if existing != nil {
                    Button("删除策略组", role: .destructive) {
                        showDeleteConfirm = true
                    }
                }
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(existing == nil ? "创建" : "保存") { saveGroup() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
            .padding(16)
        }
        .frame(width: 480, height: 500)
        .onAppear {
            selectedMembers = selectedMembers.intersection(candidateMembers)
        }
        .confirmationDialog(
            "确认删除自定义策略组？",
            isPresented: $showDeleteConfirm,
            titleVisibility: .visible
        ) {
            Button("删除", role: .destructive) {
                guard let existing else { return }
                Task {
                    await appState.deleteCustomGroup(id: existing.id)
                    dismiss()
                }
            }
            Button("取消", role: .cancel) {}
        } message: {
            Text("删除后引用此策略组的规则将被自动禁用。")
        }
    }

    private var candidateMembers: [String] {
        var list = appState.config.activeNodes.map(\.name)
        if !list.isEmpty {
            list.insert(contentsOf: [TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback], at: 0)
        }
        list.append(TsubasaXConstants.outboundDirect)
        return MacOutboundNaming.deduplicated(list)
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
        let forbiddenTags = Set(otherGroupTags)
            .union(appState.config.nodes.map(\.name))
            .union(TsubasaXConstants.reservedOutboundTags)
        guard !forbiddenTags.contains(trimmed) else {
            errorMessage = "策略组名称与现有节点或内置策略组冲突"
            return
        }
        let ordered = candidateMembers.filter { selectedMembers.contains($0) }
        guard !ordered.isEmpty else {
            errorMessage = "请至少选择一个有效成员"
            return
        }

        let trimmedInterval = intervalText.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveInterval: String?
        if groupType == .selector {
            effectiveInterval = nil
        } else if trimmedInterval.isEmpty {
            effectiveInterval = "5m"
        } else if Self.isValidDurationString(trimmedInterval) {
            effectiveInterval = trimmedInterval
        } else {
            errorMessage = "健康检查周期格式无效，示例：30s、5m、1h"
            return
        }

        var toleranceMS: UInt16?
        if groupType == .urltest {
            let trimmedTol = toleranceText.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmedTol.isEmpty {
                toleranceMS = 50
            } else if let parsed = UInt16(trimmedTol), parsed <= 5000 {
                toleranceMS = parsed
            } else {
                errorMessage = "延迟切换容差需为 0–5000 之间的整数"
                return
            }
        }

        let preservedDefault: String? = if groupType == .selector {
            if let existingDefault = existing?.defaultMember, ordered.contains(existingDefault) {
                existingDefault
            } else {
                ordered.first
            }
        } else {
            nil
        }

        let group = CustomGroupConfig(
            id: existing?.id ?? UUID(),
            tag: trimmed,
            groupType: groupType,
            outbounds: ordered,
            defaultMember: preservedDefault,
            interval: effectiveInterval,
            toleranceMS: toleranceMS,
            strategy: groupType == .loadbalance ? loadBalanceStrategy : nil,
            interruptExistConnections: interruptConnections
        )

        Task {
            if existing == nil {
                await appState.addCustomGroup(group)
            } else {
                await appState.updateCustomGroup(group)
            }
            dismiss()
        }
    }

    private static func isValidDurationString(_ value: String) -> Bool {
        let pattern = #"^([1-9][0-9]*(ns|us|ms|s|m|h))+$"#
        return value.range(of: pattern, options: .regularExpression) != nil
    }
}

extension CustomGroupType {
    var desktopTitle: String {
        switch self {
        case .selector: return "手动选择"
        case .urltest: return "自动测速"
        case .fallback: return "故障转移"
        case .loadbalance: return "负载均衡"
        }
    }
}
