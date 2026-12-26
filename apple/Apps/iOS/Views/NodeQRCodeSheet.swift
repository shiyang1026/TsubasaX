import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI
import TsubasaXDesignSystem
import UIKit

enum QRCodeImageRenderer {
    static func renderImage(from payload: String, targetDimension: CGFloat = 640) -> UIImage? {
        guard !payload.isEmpty else { return nil }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let extent = output.extent.integral
        guard extent.width > 0, extent.height > 0 else { return nil }
        let scale = max(1, floor(targetDimension / max(extent.width, extent.height)))
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let ciContext = CIContext(options: [.cacheIntermediates: false])
        guard let cgImage = ciContext.createCGImage(scaled, from: scaled.extent) else { return nil }
        return UIImage(cgImage: cgImage)
    }
}

struct NodeQRCodeSheet: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss

    let nodeName: String
    let server: String
    let uri: String

    @State private var qrImage: UIImage?
    @State private var copiedCounter = 0

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: TsubasaXSpacing.lg) {
                    VStack(spacing: 4) {
                        Text(nodeName)
                            .font(.headline)
                            .multilineTextAlignment(.center)
                        Text(server)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, TsubasaXSpacing.sm)

                    TsubasaXSurfaceCard(padding: TsubasaXSpacing.lg) {
                        VStack(spacing: TsubasaXSpacing.md) {
                            if let qrImage {
                                Image(uiImage: qrImage)
                                    .interpolation(.none)
                                    .resizable()
                                    .scaledToFit()
                                    .frame(maxWidth: 260, maxHeight: 260)
                                    .padding(TsubasaXSpacing.md)
                                    .background(
                                        Color.white,
                                        in: RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
                                    )
                                    .accessibilityLabel("节点 \(nodeName) 的分享二维码")
                            } else {
                                ContentUnavailableView(
                                    "无法生成二维码",
                                    systemImage: "qrcode",
                                    description: Text("节点分享链接内容过长或格式无效")
                                )
                                .frame(height: 240)
                            }

                            Text("该二维码包含节点连接凭据，请仅分享给可信设备")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .frame(maxWidth: .infinity)
                    }

                    VStack(spacing: TsubasaXSpacing.sm) {
                        if let qrImage {
                            let shareImage = Image(uiImage: qrImage)
                            ShareLink(
                                item: shareImage,
                                preview: SharePreview("TsubasaX 节点：\(nodeName)", image: shareImage)
                            ) {
                                Label("保存或分享二维码图片", systemImage: "square.and.arrow.up")
                                    .frame(maxWidth: .infinity)
                            }
                            .buttonStyle(.borderedProminent)
                            .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
                            .controlSize(.large)
                        }

                        Button {
                            UIPasteboard.general.string = uri
                            copiedCounter += 1
                        } label: {
                            Label(
                                copiedCounter > 0 ? "已复制 tsubasa:// 链接" : "复制 tsubasa:// 链接",
                                systemImage: copiedCounter > 0 ? "checkmark.circle.fill" : "doc.on.doc"
                            )
                            .frame(maxWidth: .infinity)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.large)
                        .sensoryFeedback(.success, trigger: copiedCounter)
                    }
                }
                .padding(.horizontal, TsubasaXSpacing.lg)
                .padding(.bottom, TsubasaXSpacing.xl)
                .tsubasaxReadableWidth(TsubasaXLayout.compactReadableMaxWidth)
            }
            .background(TsubasaXPalette.canvasBackground(for: colorScheme))
            .navigationTitle("节点二维码")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
            .task(id: uri) {
                let payload = uri
                let rendered = await Task.detached(priority: .userInitiated) {
                    QRCodeImageRenderer.renderImage(from: payload)
                }.value
                qrImage = rendered
            }
        }
    }
}
