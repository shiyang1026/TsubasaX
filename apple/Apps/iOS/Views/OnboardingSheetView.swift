import OroDesignSystem
import OroShared
import SwiftUI
import UIKit

struct OnboardingSheetView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.dismiss) private var dismiss

    @State private var step = 0
    @State private var importInput = ""
    @State private var isImporting = false
    @State private var showScanner = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            VStack(spacing: 20) {
                stepIndicator
                    .padding(.top, 12)

                Group {
                    switch step {
                    case 0:
                        importStepView
                    case 1:
                        permissionStepView
                    default:
                        readyStepView
                    }
                }
                .animation(.snappy(duration: 0.24), value: step)
            }
            .padding(.horizontal, 20)
            .navigationTitle("快速引导")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("稍后设置") {
                        appState.config.settings.onboardingCompleted = true
                        appState.saveConfig()
                        dismiss()
                    }
                }
            }
            .sheet(isPresented: $showScanner) {
                QRScannerSheet { payload in
                    importInput = payload.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            }
        }
    }
}

extension OnboardingSheetView {
    private var stepIndicator: some View {
        HStack(spacing: 8) {
            ForEach(0..<3, id: \.self) { idx in
                Capsule()
                    .fill(idx <= step ? Color.accentColor : Color.secondary.opacity(0.25))
                    .frame(height: 4)
            }
        }
    }

    private var importStepView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("第 1 步：导入订阅或节点", systemImage: "link.badge.plus")
                .font(.title3.weight(.semibold))
            Text("粘贴 oro-control 远端订阅地址（/sub/<token>）或单条 tsubasa:// 节点链接。密码派生仅在主应用完成，不会占用 VPN 扩展内存。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            TextField("https://... 或 tsubasa://...", text: $importInput, axis: .vertical)
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                .lineLimit(2...4)
                .padding(12)
                .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 10))

            HStack(spacing: 8) {
                Button("读取剪贴板") {
                    if let text = UIPasteboard.general.string {
                        importInput = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    }
                }
                .buttonStyle(.bordered)

                Button {
                    showScanner = true
                } label: {
                    Image(systemName: "qrcode.viewfinder")
                }
                .buttonStyle(.bordered)
                .accessibilityLabel("扫描二维码")

                Spacer()
                Button {
                    Task { await performImport() }
                } label: {
                    if isImporting {
                        ProgressView()
                    } else {
                        Text("导入并继续")
                    }
                }
                .buttonStyle(.borderedProminent)
                .disabled(importInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || isImporting)
            }

            if let errorMessage {
                Text(errorMessage)
                    .font(.footnote)
                    .foregroundStyle(.red)
            }
            Spacer()
        }
        .padding(.top, 8)
    }

    private var permissionStepView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("第 2 步：授予系统 VPN 权限", systemImage: "lock.shield")
                .font(.title3.weight(.semibold))
            Text("点击下方按钮后，iOS 将弹出系统 VPN 配置确认提示，请选择“允许”并输入设备密码以创建 Oro Proxy 隧道配置。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            if appState.vpnPermissionDenied {
                OroNoticeBanner(
                    style: .warning,
                    title: "尚未获得 VPN 权限",
                    message: "请再次点击下方按钮授权，或前往系统设置 -> 通用 -> VPN 与设备管理确认配置状态。"
                )
            } else if let err = appState.lastErrorMessage {
                OroNoticeBanner(
                    style: .error,
                    title: "启动连接失败",
                    message: err
                )
            }

            Button {
                Task {
                    await appState.connect()
                    if appState.config.hasActiveNodes,
                       !appState.vpnPermissionDenied,
                       appState.lastErrorMessage == nil
                    {
                        step = 2
                    }
                }
            } label: {
                Text("授权并连接")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .disabled(appState.isTransitioning)

            Button("暂不连接，直接进入主页") {
                step = 2
            }
            .frame(maxWidth: .infinity)
            .buttonStyle(.bordered)
            Spacer()
        }
        .padding(.top, 8)
    }

    private var readyStepView: some View {
        VStack(alignment: .leading, spacing: 16) {
            Label("第 3 步：准备就绪", systemImage: "checkmark.seal.fill")
                .font(.title3.weight(.semibold))
            Text("内置国内分流规则集已就绪，扩展内存护栏已启用。您可以在“设置”页随时更新规则集或导出脱敏诊断包。")
                .font(.subheadline)
                .foregroundStyle(.secondary)

            Button {
                appState.config.settings.onboardingCompleted = true
                appState.saveConfig()
                dismiss()
            } label: {
                Text("开始使用")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            Spacer()
        }
        .padding(.top, 8)
    }

    private func performImport() async {
        let trimmed = importInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        isImporting = true
        errorMessage = nil
        defer { isImporting = false }

        do {
            let lower = trimmed.lowercased()
            if lower.hasPrefix("oroproxy://"),
               let parsedURL = URL(string: trimmed),
               let extracted = appState.extractOroProxySubscription(from: parsedURL)
            {
                try await appState.addSubscription(
                    name: extracted.name,
                    urlString: extracted.url,
                    cadence: .daily
                )
            } else if lower.hasPrefix("https://") || lower.hasPrefix("http://") {
                try await appState.addSubscription(name: "", urlString: trimmed, cadence: .daily)
            } else {
                _ = try await appState.importURIsOrPayload(trimmed)
            }
            step = 1
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
