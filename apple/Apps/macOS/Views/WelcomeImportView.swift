import AppKit
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared
import UniformTypeIdentifiers

struct WelcomeImportView: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(MacShellState.self) private var shell: MacShellState?
    let appState: MacAppState
    let onSkip: () -> Void

    @State private var inputText = ""
    @State private var isImporting = false
    @State private var isDropTargeted = false

    var body: some View {
        let isExpanded = shell?.isSidebarExpanded ?? true
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                HStack(spacing: 0) {
                    Color.clear
                        .frame(width: 66, height: 1)
                    MacGlassIconButton(systemImage: "sidebar.leading", help: "显示侧边栏", fontSize: 13) {
                        shell?.toggleSidebar()
                    }
                    Color.clear
                        .frame(width: 8, height: 1)
                }
                .frame(width: isExpanded ? 0 : 102, alignment: .trailing)
                .clipped()
                .opacity(isExpanded ? 0 : 1)
                .allowsHitTesting(!isExpanded)
                .accessibilityHidden(isExpanded)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, MacLayout.pageHorizontalPadding)
            .frame(height: MacLayout.headerHeight)
            .background(WindowDragRegion())
            Spacer(minLength: 0)
            card
            Spacer(minLength: 0)
            Color.clear.frame(height: MacLayout.headerHeight)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .dropDestination(for: URL.self) { urls, _ in
            importFiles(urls)
        } isTargeted: { isDropTargeted = $0 }
    }

    private var card: some View {
        let shape = RoundedRectangle(cornerRadius: 16, style: .continuous)
        return VStack(spacing: 18) {
            VStack(spacing: 8) {
                MacBrandIconView(size: 56, cornerRadius: 13)
                    .shadow(color: Color.black.opacity(0.15), radius: 8, y: 4)
                Text("欢迎使用 TsubasaX")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("粘贴订阅链接或节点即可开始，默认系统代理零提权运行。")
                    .font(.system(size: 12.5))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
            }
            inputField
            Spacer(minLength: 4)
            footer
        }
        .padding(20)
        .frame(width: 468, height: 314)
        .background(MacPalette.cardSurface(scheme), in: shape)
        .overlay(
            shape.strokeBorder(
                isDropTargeted
                    ? MacPalette.brand(scheme)
                    : Color.white.opacity(scheme == .dark ? 0.12 : 0.9),
                lineWidth: isDropTargeted ? 1.5 : 1
            )
        )
        .shadow(color: Color.black.opacity(scheme == .dark ? 0.4 : 0.16), radius: 22, y: 12)
    }

    private var inputField: some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return HStack(spacing: 8) {
            TextField(text: $inputText) {
                Text(verbatim: "https://… 或 tsubasa://…")
            }
            .textFieldStyle(.plain)
            .font(.system(size: 12.5))
            .foregroundStyle(MacPalette.primaryText(scheme))
            .onSubmit { performImport() }

            Button {
                if let clip = NSPasteboard.general.string(forType: .string) {
                    inputText = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "doc.on.clipboard")
                        .font(.system(size: 11.5))
                    Text("粘贴")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(MacPalette.brand(scheme))
                .padding(.horizontal, 9)
                .frame(height: 24)
                .background(
                    MacPalette.brand(scheme).opacity(0.10),
                    in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(MacPressableStyle())
        }
        .padding(.horizontal, 12)
        .frame(height: 36)
        .background(MacPalette.canvas(scheme), in: shape)
        .overlay(shape.strokeBorder(MacPalette.separator(scheme), lineWidth: 0.9))
    }

    private var footer: some View {
        let canImport = !inputText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty && !isImporting
        return HStack {
            Text("拖放文件亦可直接导入")
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            Spacer()
            Button(action: onSkip) {
                Text("跳过")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .padding(.horizontal, 12)
                    .frame(height: 30)
                    .contentShape(Rectangle())
            }
            .buttonStyle(MacPressableStyle())
            .keyboardShortcut(.cancelAction)

            Button(action: performImport) {
                Group {
                    if isImporting {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("导入并开始")
                    }
                }
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(.white)
                .padding(.horizontal, 16)
                .frame(height: 30)
                .background(
                    MacPalette.prominentFill(scheme).opacity(canImport || isImporting ? 1 : 0.45),
                    in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(MacPressableStyle())
            .keyboardShortcut(.defaultAction)
            .disabled(!canImport)
        }
    }

    private func performImport() {
        let raw = inputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !raw.isEmpty, !isImporting else { return }
        Task {
            isImporting = true
            await appState.importRawText(raw)
            isImporting = false
        }
    }

    // Subscription exports are a few KiB; cap total dropped payload at 1 MiB to avoid memory spikes.
    private nonisolated static let maxDroppedBytes = 1 << 20

    private func importFiles(_ urls: [URL]) -> Bool {
        let fileURLs = urls.filter(\.isFileURL)
        guard !fileURLs.isEmpty, !isImporting else { return false }
        isImporting = true
        Task {
            let result = await Task.detached(priority: .userInitiated) {
                Self.readDroppedFiles(fileURLs, maxTotalBytes: Self.maxDroppedBytes)
            }.value
            if let errorMessage = result.errorMessage {
                appState.showToast(errorMessage, style: .warning)
                isImporting = false
                return
            }
            guard !result.payload.isEmpty else {
                appState.showToast("拖入的文件为空或不是可读文本", style: .warning)
                isImporting = false
                return
            }
            await appState.importRawText(result.payload)
            isImporting = false
        }
        return true
    }

    private nonisolated static func readDroppedFiles(
        _ urls: [URL],
        maxTotalBytes: Int
    ) -> (payload: String, errorMessage: String?) {
        var remaining = maxTotalBytes
        var chunks: [String] = []
        for rawURL in urls {
            let resolved = rawURL.resolvingSymlinksInPath()
            guard let values = try? resolved.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
                  values.isRegularFile == true,
                  let size = values.fileSize
            else {
                continue
            }
            guard size <= remaining else {
                return ("", "拖入文件总大小超过 1 MiB 上限")
            }
            guard let data = try? Data(contentsOf: resolved, options: .mappedIfSafe),
                  data.count <= remaining
            else {
                return ("", "拖入文件读取失败或超过 1 MiB 上限")
            }
            remaining -= data.count
            if let text = String(data: data, encoding: .utf8) {
                chunks.append(text)
            }
        }
        let joined = chunks.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
        return (joined, nil)
    }
}
