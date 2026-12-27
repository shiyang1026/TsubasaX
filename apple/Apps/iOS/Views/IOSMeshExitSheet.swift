import SwiftUI
import TsubasaXShared

struct IOSMeshExitSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss
    let exitName: String
    let existing: MeshExitConfig?
    let relayCandidates: [MeshNodeView]

    @State private var selectedVia: String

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
                    LabeledContent("内网域名") {
                        Text("\(exitName).internal")
                            .font(.subheadline.monospaced())
                    }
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
            .navigationTitle(existing == nil ? "添加为代理出口" : "修改出口路径")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button(existing == nil ? "添加" : "保存") {
                        appState.saveMeshExit(
                            exitName: exitName,
                            viaNode: selectedVia,
                            existingID: existing?.id
                        )
                        dismiss()
                    }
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
