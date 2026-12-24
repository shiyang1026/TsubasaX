import OroDesignSystem
import OroShared
import SwiftUI

struct VPNAuthorizationSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: OroSpacing.xl) {
                    OroIconBadge(
                        "lock.shield.fill",
                        tint: OroPalette.badgeGold(for: colorScheme),
                        size: 56
                    )
                    .padding(.top, OroSpacing.lg)

                    VStack(spacing: 6) {
                        Text("启用 VPN 配置")
                            .font(.title3.weight(.semibold))
                        Text("请在系统弹窗中点击“允许”")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }

                    if appState.vpnPermissionDenied {
                        OroInlineNoticeRow(
                            style: .warning,
                            message: "请在“设置 › 通用 › VPN 与设备管理”中允许"
                        )
                    } else if let err = appState.lastErrorMessage {
                        OroInlineNoticeRow(style: .error, message: err)
                    }

                    VStack(spacing: 10) {
                        Button {
                            Task { await appState.connect() }
                        } label: {
                            HStack(spacing: OroSpacing.sm) {
                                if appState.isTransitioning {
                                    ProgressView()
                                        .tint(.white)
                                }
                                Text(appState.isTransitioning ? "连接中…" : "允许并连接")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .tint(OroPalette.prominentBrandFill(for: colorScheme))
                        .disabled(appState.isTransitioning)

                        Button("稍后") {
                            dismiss()
                        }
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .padding(.top, 2)
                    }
                }
                .padding(.horizontal, OroSpacing.xl)
                .padding(.bottom, OroSpacing.xl)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("关闭") { dismiss() }
                }
            }
            .onChange(of: appState.lifecycleState) { _, newState in
                if newState == .connected || newState == .degraded {
                    dismiss()
                }
            }
        }
    }
}
