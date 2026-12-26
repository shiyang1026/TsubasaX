import AppKit
import CoreGraphics
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared
import UniformTypeIdentifiers

struct NodeQRCodePayload: Identifiable, Equatable {
    let id = UUID()
    let nodeName: String
    let shareURI: String
}

struct NodeQRCodeSheet: View {
    @Environment(\.dismiss) private var dismiss
    let payload: NodeQRCodePayload
    let onToast: (String, TsubasaXToastStyle) -> Void

    @State private var qrImage: CGImage?
    @State private var errorMessage: String?

    var body: some View {
        VStack(spacing: 14) {
            Text("分享节点「\(payload.nodeName)」")
                .font(.headline)
                .lineLimit(1)

            if let qrImage {
                Image(decorative: qrImage, scale: 1)
                    .interpolation(.none)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 220, height: 220)
                    .padding(14)
                    .background(Color.white, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 12, style: .continuous)
                            .strokeBorder(Color.black.opacity(0.08), lineWidth: 1)
                    )
            } else if let errorMessage {
                TsubasaXInlineNoticeRow(style: .error, message: errorMessage)
            } else {
                ProgressView()
                    .frame(width: 220, height: 220)
            }

            Text("使用 TsubasaX 扫码或导入图片即可添加此节点")
                .font(.caption)
                .foregroundStyle(.secondary)

            HStack(spacing: 8) {
                Button("复制链接") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(payload.shareURI, forType: .string)
                    onToast("已复制节点分享链接", .success)
                }
                Button("复制图片") {
                    copyQRImageToPasteboard()
                }
                .disabled(qrImage == nil)
                Button("保存 PNG…") {
                    saveQRImageAsPNG()
                }
                .disabled(qrImage == nil)
                Spacer()
                Button("完成") { dismiss() }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 390)
        .onAppear { generateQR() }
    }

    private func generateQR() {
        do {
            qrImage = try QRCodeCodec.makeImage(payload: payload.shareURI, moduleScale: 10)
            errorMessage = nil
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func copyQRImageToPasteboard() {
        guard let qrImage else { return }
        do {
            let png = try QRCodeCodec.pngData(of: qrImage)
            NSPasteboard.general.clearContents()
            NSPasteboard.general.setData(png, forType: .png)
            onToast("已复制二维码图片", .success)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    private func saveQRImageAsPNG() {
        guard let qrImage else { return }
        let panel = NSSavePanel()
        panel.title = "保存节点二维码"
        panel.allowedContentTypes = [.png]
        let safeName = payload.nodeName
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
        panel.nameFieldStringValue = "\(safeName)-qr.png"
        panel.canCreateDirectories = true
        guard panel.runModal() == .OK, let destination = panel.url else { return }
        do {
            let png = try QRCodeCodec.pngData(of: qrImage)
            try png.write(to: destination, options: .atomic)
            onToast("二维码已保存", .success)
        } catch {
            errorMessage = "保存失败：\(error.localizedDescription)"
        }
    }
}
