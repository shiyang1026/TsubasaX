import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore

struct MacUpdateStatusView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Bindable var appState: MacAppState

    var body: some View {
        switch appState.updater.checkState {
        case .idle:
            EmptyView()
        case .checking:
            HStack(spacing: 8) {
                ProgressView()
                    .controlSize(.small)
                Text("正在查询 GitHub Releases 最新版本…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .upToDate(currentVersion):
            HStack(spacing: 6) {
                Image(systemName: "checkmark.circle.fill")
                    .foregroundStyle(TsubasaXPalette.connected(for: colorScheme))
                Text("已是最新版本（v\(currentVersion)）")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        case let .updateAvailable(info):
            updateAvailableView(info)
        case let .downloading(info, receivedBytes, totalBytes):
            downloadingView(info: info, receivedBytes: receivedBytes, totalBytes: totalBytes)
        case let .readyToInstall(info, downloaded):
            readyToInstallView(info: info, downloaded: downloaded)
        case let .failed(message):
            HStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(TsubasaXPalette.warning(for: colorScheme))
                Text("检查或下载失败：\(message)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
    }

    private func updateAvailableView(_ info: MacAppUpdateInfo) -> some View {
        HStack(spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text("发现新版本 v\(info.version)")
                    .font(.system(size: 12, weight: .semibold))
                if let dmgName = info.dmgAssetName {
                    Text(dmgName)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            Spacer()
            Button("发布页") {
                appState.updater.openDownloadURL(info.htmlURL)
            }
            if info.dmgDownloadURL != nil {
                Button("下载安装包") {
                    appState.updater.downloadAvailableDMG()
                }
                .buttonStyle(.borderedProminent)
                .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
            } else {
                Button("前往下载") {
                    appState.updater.openDownloadURL(info.htmlURL)
                }
                .buttonStyle(.borderedProminent)
                .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
            }
        }
    }

    private func downloadingView(
        info: MacAppUpdateInfo,
        receivedBytes: Int64,
        totalBytes: Int64
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("正在下载 v\(info.version) 安装包…")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(formatProgress(received: receivedBytes, total: totalBytes))
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                Button("取消") {
                    appState.updater.cancelDownload()
                }
            }
            if totalBytes > 0 {
                ProgressView(value: Double(receivedBytes), total: Double(totalBytes))
                    .progressViewStyle(.linear)
            } else {
                ProgressView()
                    .progressViewStyle(.linear)
            }
        }
    }

    private func readyToInstallView(
        info: MacAppUpdateInfo,
        downloaded: DownloadedMacDMG
    ) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: "checkmark.seal.fill")
                    .foregroundStyle(TsubasaXPalette.connected(for: colorScheme))
                let checksumTag = downloaded.verifiedAgainstChecksums ? "SHA-256 已校验" : "GitHub HTTPS 已验证"
                Text("v\(info.version) 已下载（\(checksumTag)）")
                    .font(.system(size: 12, weight: .semibold))
            }
            Text("点击打开 DMG 前将自动优雅断开代理并恢复系统网络设置，拖入 Applications 覆盖后重新启动即可。")
                .font(.caption2)
                .foregroundStyle(.secondary)
            HStack(spacing: 8) {
                Button("在访达中显示") {
                    appState.updater.revealDownloadedDMGInFinder()
                }
                Button("发布页") {
                    appState.updater.openDownloadURL(info.htmlURL)
                }
                Spacer()
                Button(appState.isActive ? "断开代理并打开安装包" : "打开安装包") {
                    Task { await appState.updater.stopProxyAndOpenDownloadedDMG() }
                }
                .buttonStyle(.borderedProminent)
                .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
                .disabled(appState.updater.isPreparingInstaller)
            }
        }
    }

    private func formatProgress(received: Int64, total: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.countStyle = .file
        let receivedText = formatter.string(fromByteCount: received)
        if total > 0 {
            let totalText = formatter.string(fromByteCount: total)
            return "\(receivedText) / \(totalText)"
        }
        return receivedText
    }
}
