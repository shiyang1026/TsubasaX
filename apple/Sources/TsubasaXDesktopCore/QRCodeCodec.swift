import CoreGraphics
import CoreImage
import CoreImage.CIFilterBuiltins
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision

public enum QRCodeCodecError: LocalizedError, Sendable, Equatable {
    case emptyPayload
    case payloadTooLarge
    case renderFailed
    case imageTooLarge(Int)
    case unreadableImage
    case noQRCodeFound

    public var errorDescription: String? {
        switch self {
        case .emptyPayload:
            return "二维码内容为空"
        case .payloadTooLarge:
            return "内容超出二维码容量，无法生成"
        case .renderFailed:
            return "二维码图像渲染失败"
        case let .imageTooLarge(bytes):
            return "图片过大（\(bytes / 1_048_576) MiB），请裁剪后重试"
        case .unreadableImage:
            return "无法读取图片内容"
        case .noQRCodeFound:
            return "图片中未识别到二维码"
        }
    }
}

public enum QRCodeCodec {
    // Bounds the decoded bitmap held by Vision; screenshots and camera photos stay far below this.
    public static let maxImageBytes = 32 * 1_048_576

    public static func makeImage(payload: String, moduleScale: CGFloat = 10) throws -> CGImage {
        guard !payload.isEmpty else {
            throw QRCodeCodecError.emptyPayload
        }
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(payload.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else {
            throw QRCodeCodecError.payloadTooLarge
        }
        let scale = max(1, moduleScale.rounded())
        let scaled = output.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
        let context = CIContext(options: [.cacheIntermediates: false])
        guard let image = context.createCGImage(scaled, from: scaled.extent.integral) else {
            throw QRCodeCodecError.renderFailed
        }
        return image
    }

    public static func pngData(of image: CGImage) throws -> Data {
        let buffer = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(
            buffer as CFMutableData,
            UTType.png.identifier as CFString,
            1,
            nil
        ) else {
            throw QRCodeCodecError.renderFailed
        }
        CGImageDestinationAddImage(destination, image, nil)
        guard CGImageDestinationFinalize(destination) else {
            throw QRCodeCodecError.renderFailed
        }
        return buffer as Data
    }

    // Synchronous Vision pass; callers run it off the main actor.
    public static func decodePayloads(imageData: Data) throws -> [String] {
        guard !imageData.isEmpty else {
            throw QRCodeCodecError.unreadableImage
        }
        guard imageData.count <= maxImageBytes else {
            throw QRCodeCodecError.imageTooLarge(imageData.count)
        }
        let request = VNDetectBarcodesRequest()
        request.symbologies = [.qr]
        let handler = VNImageRequestHandler(data: imageData, options: [:])
        do {
            try handler.perform([request])
        } catch {
            throw QRCodeCodecError.unreadableImage
        }
        var seen = Set<String>()
        let payloads = (request.results ?? []).compactMap { observation -> String? in
            let text = observation.payloadStringValue?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            guard !text.isEmpty, seen.insert(text).inserted else { return nil }
            return text
        }
        guard !payloads.isEmpty else {
            throw QRCodeCodecError.noQRCodeFound
        }
        return payloads
    }
}
