import SwiftUI
import TsubasaXShared

struct MacMeshExitSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let exitName: String
    let existing: MeshExitConfig?
    let relayCandidates: [MeshNodeView]

    @State private var selectedVia: String
    @State private var isSubmitting = false

    init(
        appState: MacAppState,
        exitName: String,
        existing: MeshExitConfig?,
        relayCandidates: [MeshNodeView]
    ) {
        self.appState = appState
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
        VStack(spacing: 0) {
            Form {
                Section("配置代理出口路径") {
                    LabeledContent("目标出口") {
                        Text("\(exitName).internal")
                            .font(.system(size: 12.5, design: .monospaced))
                    }
                    Picker("出口路径", selection: $selectedVia) {
                        Text("直连").tag("")
                        ForEach(relayCandidates) { candidate in
                            Text("经 \(candidate.name) 中转").tag(candidate.name)
                        }
                    }
                }
                Section {
                    Text(routePreview)
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button(existing == nil ? "添加出口" : "保存路径") { submit() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 420, height: 230)
    }

    private var routePreview: String {
        if selectedVia.isEmpty {
            return "直连 -> \(exitName).internal"
        }
        return "经 \(selectedVia) 中转 -> \(exitName).internal"
    }

    private func submit() {
        isSubmitting = true
        Task {
            defer { isSubmitting = false }
            await appState.saveMeshExit(
                exitName: exitName,
                viaNode: selectedVia,
                existingID: existing?.id
            )
            dismiss()
        }
    }
}
