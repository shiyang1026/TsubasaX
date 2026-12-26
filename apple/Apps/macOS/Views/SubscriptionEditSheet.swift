import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct EditSubscriptionSheet: View {
    @Environment(\.dismiss) private var dismiss
    let appState: MacAppState
    let subscription: SubscriptionSource

    @State private var name: String
    @State private var url: String
    @State private var cadence: SubscriptionCadence
    @State private var enabled: Bool
    @State private var errorMessage: String?
    @State private var isSubmitting = false

    init(appState: MacAppState, subscription: SubscriptionSource) {
        self.appState = appState
        self.subscription = subscription
        _name = State(initialValue: subscription.name)
        _url = State(initialValue: subscription.url)
        _cadence = State(initialValue: subscription.cadence)
        _enabled = State(initialValue: subscription.enabled)
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                Section("订阅配置") {
                    TextField("名称", text: $name, prompt: Text("例如：主力机场"))
                    TextField("订阅地址", text: $url, prompt: Text("https://..."))
                    Picker("自动更新周期", selection: $cadence) {
                        ForEach(SubscriptionCadence.allCases) { item in
                            Text(item.desktopTitle).tag(item)
                        }
                    }
                    Toggle("启用该订阅源", isOn: $enabled)
                }

                if let errorMessage {
                    Section {
                        TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
                    }
                }
            }
            .formStyle(.grouped)

            HStack {
                Button("保存并刷新") { submit(forceRefresh: true) }
                    .disabled(isSubmitting || !enabled)
                Spacer()
                Button("取消") { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Button("保存") { submit(forceRefresh: false) }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .disabled(isSubmitting)
            }
            .padding(16)
        }
        .frame(width: 460, height: 300)
    }

    private func submit(forceRefresh: Bool) {
        isSubmitting = true
        errorMessage = nil
        let draft = MacSubscriptionEditDraft(
            name: name,
            urlString: url,
            cadence: cadence,
            enabled: enabled
        )
        Task {
            do {
                try await appState.updateSubscription(
                    id: subscription.id,
                    draft: draft,
                    forceRefresh: forceRefresh
                )
                isSubmitting = false
                dismiss()
            } catch {
                errorMessage = error.localizedDescription
                isSubmitting = false
            }
        }
    }
}

extension SubscriptionCadence {
    var desktopTitle: String {
        switch self {
        case .manual: return "仅手动"
        case .every6Hours: return "每 6 小时"
        case .daily: return "每日"
        case .weekly: return "每周"
        }
    }
}
