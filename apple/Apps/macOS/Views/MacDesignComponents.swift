import AppKit
import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

@MainActor
enum MacBrandAssets {
    private static var cache: [String: NSImage] = [:]

    static func loadImage(named name: String, isTemplate: Bool = false) -> NSImage? {
        let key = "\(name)|\(isTemplate)"
        if let cached = cache[key] {
            return cached
        }
        if let catalogImage = NSImage(named: NSImage.Name(name)),
           let copy = catalogImage.copy() as? NSImage
        {
            copy.isTemplate = isTemplate
            cache[key] = copy
            return copy
        }
        // Fallback for local CLT bundles where loose @1x/@2x PNGs live in Contents/Resources/.
        if let url = Bundle.main.url(forResource: "\(name)@2x", withExtension: "png")
            ?? Bundle.main.url(forResource: name, withExtension: "png"),
           let img = NSImage(contentsOf: url)
        {
            if url.lastPathComponent.contains("@2x") {
                img.size = NSSize(width: img.size.width / 2, height: img.size.height / 2)
            }
            img.isTemplate = isTemplate
            cache[key] = img
            return img
        }
        return nil
    }
}

struct MacBrandIconView: View {
    let size: CGFloat
    let cornerRadius: CGFloat

    init(size: CGFloat = 28, cornerRadius: CGFloat = 7) {
        self.size = size
        self.cornerRadius = cornerRadius
    }

    var body: some View {
        Group {
            if let nsImage = MacBrandAssets.loadImage(named: "BrandIcon") {
                Image(nsImage: nsImage)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFill()
            } else {
                ZStack {
                    Color.black
                    Image(systemName: "wind")
                        .font(.system(size: size * 0.48, weight: .bold))
                        .foregroundStyle(.orange)
                }
            }
        }
        .frame(width: size, height: size)
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}

struct MacMenuBarIconView: View {
    let isActive: Bool

    var body: some View {
        Group {
            if let nsImage = MacBrandAssets.loadImage(named: "MenuBarIcon", isTemplate: true) {
                Image(nsImage: nsImage)
                    .renderingMode(.template)
                    .resizable()
                    .interpolation(.high)
                    .scaledToFit()
            } else {
                Image(systemName: "network")
            }
        }
        .frame(width: 17, height: 17)
        .opacity(isActive ? 1.0 : 0.58)
    }
}
