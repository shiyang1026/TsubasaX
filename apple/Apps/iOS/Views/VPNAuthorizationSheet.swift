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
                    Image(systemName: "lock.shield.fill")
                        .font(.system(size: 48, weight: .medium))
                        .foregroundStyle(OroPalette.brand(for: colorScheme))
                        .padding(.top, OroSpacing.lg)
                        .accessibilityHidden(true)

                    VStack(spacing: OroSpacing.sm) {
                        Text("允许添加 VPN 配置")
                            .font(.title2.weight(.semibold))
                            .multilineTextAlignment(.center)

                        Text("节点已准备就绪。点击下方按钮后，系统将弹出 VPN 授权提示，请选择“允许”并完成面容或密码验证。")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                    }

                    if appState.vpnPermissionDenied {
                        OroSurfaceCard {
                            OroNoticeBanner(
                                style: .warning,
                                title: "尚未获得系统 VPN 权限",
                                message: "请再次点击下方按钮发起授权，或前往系统“设置 -> 通用 -> VPN 与设备管理”检查配置状态。"
                            )
                        }
                    } else if let err = appState.lastErrorMessage {
                        OroSurfaceCard {
                            OroNoticeBanner(
                                style: .error,
                                title: "连接未能完成",
                                message: err
                            )
                        }
                    }

                    VStack(spacing: OroSpacing.md) {
                        Button {
                            Task { await appState.connect() }
                        } label: {
                            HStack(spacing: OroSpacing.sm) {
                                if appState.isTransitioning {
                                    ProgressView()
                                        .tint(.white)
                                }
                                Text(appState.isTransitioning ? "正在建立连接…" : "授权并立即连接")
                                    .fontWeight(.semibold)
                            }
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.borderedProminent)
                        .controlSize(.large)
                        .disabled(appState.isTransitioning)

                        Button("暂不连接，进入主页") {
                            dismiss()
                        }
                        .buttonStyle(.bordered)
                        .frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, OroSpacing.xl)
                .padding(.bottom, OroSpacing.xl)
                .frame(maxWidth: .infinity)
            }
            .scrollBounceBehavior(.basedOnSize)
            .navigationTitle("启用代理")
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
