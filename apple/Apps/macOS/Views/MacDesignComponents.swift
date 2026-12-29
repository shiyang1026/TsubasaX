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

enum MacPortDisplay {
    static func formatPort(_ port: Int) -> String {
        String(port)
    }

    static func formatPort(_ port: UInt16) -> String {
        String(port)
    }

    static func formatPort(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = Int(trimmed) {
            return String(value)
        }
        return trimmed
    }

    static func formatEndpoint(host: String, port: String) -> String {
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanPort = formatPort(port)
        guard !cleanHost.isEmpty else {
            return cleanPort.isEmpty ? "—" : ":\(cleanPort)"
        }
        guard !cleanPort.isEmpty else {
            return cleanHost
        }
        if cleanHost.contains(":"), !cleanHost.hasPrefix("[") {
            return "[\(cleanHost)]:\(cleanPort)"
        }
        return "\(cleanHost):\(cleanPort)"
    }
}

struct MacCardHeader<Trailing: View>: View {
    @Environment(\.colorScheme) private var scheme
    private let title: String
    private let count: Int?
    private let subtitle: String?
    private let trailing: Trailing

    init(
        _ title: String,
        count: Int? = nil,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.title = title
        self.count = count
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    var body: some View {
        HStack(alignment: .center, spacing: 8) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .lineLimit(1)

                if let count {
                    Text(verbatim: String(count))
                        .font(.system(size: 10.5, weight: .semibold).monospacedDigit())
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 1.5)
                        .background(MacPalette.subtleFill(scheme), in: Capsule())
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 11))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 8)

            trailing
        }
    }
}

extension MacCardHeader where Trailing == EmptyView {
    init(_ title: String, count: Int? = nil, subtitle: String? = nil) {
        self.init(title, count: count, subtitle: subtitle) {
            EmptyView()
        }
    }
}

// Dual-channel semantic latency pill (SF Symbol + monospacedDigit ms) so latency tiers never rely on color alone.
struct MacSemanticLatencyPill: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovered = false

    let member: String
    let delayMS: Int?
    let isTesting: Bool
    var directTitle = "直连"
    var compact = false
    var onTap: (@MainActor () -> Void)?

    var body: some View {
        let interactive = onTap != nil && !isTesting && !MacOutboundNaming.isDirect(member)
        Group {
            if let onTap, interactive {
                Button(action: onTap) {
                    pillBody(interactive: true)
                }
                .buttonStyle(.plain)
                .help("测试延迟")
            } else {
                pillBody(interactive: false)
                    .allowsHitTesting(false)
            }
        }
        .onHover { hovering in
            isHovered = interactive ? hovering : false
        }
        .onChange(of: isTesting) { _, testing in
            if testing {
                isHovered = false
            }
        }
    }

    private func pillBody(interactive: Bool) -> some View {
        let appearance = resolvedAppearance
        let fillOpacity: Double = if isHovered, interactive {
            scheme == .dark ? 0.24 : 0.16
        } else {
            appearance.usesTintFill ? (scheme == .dark ? 0.16 : 0.10) : (scheme == .dark ? 0.08 : 0.05)
        }
        let strokeOpacity: Double = if contrast == .increased {
            0.45
        } else if isHovered, interactive {
            0.30
        } else {
            appearance.usesTintFill ? 0.18 : 0.08
        }

        return HStack(spacing: compact ? 3 : 4) {
            if isTesting {
                ProgressView()
                    .controlSize(.mini)
                    .scaleEffect(0.85)
            } else if let symbol = appearance.symbol {
                Image(systemName: symbol)
                    .font(.system(size: compact ? 8.5 : 9, weight: .semibold))
                    .foregroundStyle(appearance.tint)
                    .accessibilityHidden(true)
            }
            if !isTesting {
                Text(verbatim: appearance.text)
                    .font(.system(size: compact ? 10.5 : 11, weight: .semibold).monospacedDigit())
                    .foregroundStyle(appearance.tint)
                    .contentTransition(.numericText())
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, compact ? 6 : 7)
        .frame(minWidth: isTesting ? 36 : nil, minHeight: compact ? 20 : 22)
        .background(
            appearance.fillColor.opacity(fillOpacity),
            in: Capsule()
        )
        .overlay(
            Capsule()
                .strokeBorder(appearance.fillColor.opacity(strokeOpacity), lineWidth: contrast == .increased ? 1 : 0.5)
        )
        .fixedSize(horizontal: true, vertical: false)
        .contentShape(Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityLabel(appearance.accessibilityLabel)
    }

    private var resolvedAppearance: LatencyPillAppearance {
        if isTesting {
            return LatencyPillAppearance(
                symbol: nil,
                text: "",
                tint: MacPalette.secondaryText(scheme),
                fillColor: MacPalette.secondaryText(scheme),
                usesTintFill: false,
                accessibilityLabel: "正在测速"
            )
        }
        if MacOutboundNaming.isDirect(member) {
            return LatencyPillAppearance(
                symbol: directTitle == "—" ? nil : "arrow.right",
                text: directTitle,
                tint: MacPalette.secondaryText(scheme),
                fillColor: MacPalette.secondaryText(scheme),
                usesTintFill: false,
                accessibilityLabel: directTitle == "—" ? "直连" : directTitle
            )
        }
        if let delayMS {
            let tier = LatencyTier.classify(delayMS)
            let tint = MacPalette.latency(delayMS, scheme)
            let label = delayMS > 0 ? "\(String(delayMS)) ms" : "超时"
            let a11y = delayMS > 0 ? "\(String(delayMS)) 毫秒，\(tier.accessibilityDescription)" : "测速超时"
            return LatencyPillAppearance(
                symbol: tier.symbolName,
                text: label,
                tint: tint,
                fillColor: tint,
                usesTintFill: true,
                accessibilityLabel: a11y
            )
        }
        return LatencyPillAppearance(
            symbol: onTap != nil ? "bolt" : nil,
            text: onTap != nil ? "测速" : "—",
            tint: MacPalette.tertiaryText(scheme),
            fillColor: MacPalette.secondaryText(scheme),
            usesTintFill: false,
            accessibilityLabel: onTap != nil ? "点击测试延迟" : "未测速"
        )
    }
}

private struct LatencyPillAppearance {
    let symbol: String?
    let text: String
    let tint: Color
    let fillColor: Color
    let usesTintFill: Bool
    let accessibilityLabel: String
}

struct MacSoftCopyButton: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isHovered = false
    @State private var didCopy = false
    @State private var resetTask: Task<Void, Never>?

    let title: String?
    let help: String
    let action: () -> Void

    init(title: String? = nil, help: String = "复制", action: @escaping () -> Void) {
        self.title = title
        self.help = help
        self.action = action
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        let activeTint = didCopy ? MacPalette.connected(scheme) : MacPalette.secondaryText(scheme)

        Button {
            action()
            triggerCopiedFeedback()
        } label: {
            HStack(spacing: 4) {
                Image(systemName: didCopy ? "checkmark" : "doc.on.doc")
                    .font(.system(size: 10.5, weight: .semibold))
                if let title, !title.isEmpty {
                    Text(didCopy ? "已复制" : title)
                        .font(.system(size: 11, weight: .medium))
                        .lineLimit(1)
                }
            }
            .foregroundStyle(isHovered && !didCopy ? MacPalette.primaryText(scheme) : activeTint)
            .padding(.horizontal, title == nil ? 0 : 8)
            .frame(minWidth: title == nil ? 22 : nil, minHeight: 22)
            .background(
                didCopy
                    ? MacPalette.connected(scheme).opacity(scheme == .dark ? 0.16 : 0.11)
                    : (isHovered ? MacPalette.subtleFill(scheme) : Color.clear),
                in: shape
            )
            .contentShape(shape)
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
        .onDisappear { resetTask?.cancel() }
        .help(help)
        .accessibilityLabel(didCopy ? "已复制" : help)
    }

    private func triggerCopiedFeedback() {
        resetTask?.cancel()
        withAnimation(reduceMotion ? nil : .easeOut(duration: 0.14)) {
            didCopy = true
        }
        resetTask = Task { @MainActor in
            try? await Task.sleep(for: .milliseconds(1200))
            guard !Task.isCancelled else { return }
            withAnimation(reduceMotion ? nil : .easeOut(duration: 0.18)) {
                didCopy = false
            }
        }
    }
}

struct MacEmptyStateView: View {
    @Environment(\.colorScheme) private var scheme
    let symbol: String
    let title: String
    let detail: String

    var body: some View {
        VStack(spacing: 8) {
            TsubasaXIconBadge(symbol, tint: MacPalette.secondaryText(scheme), size: 36, style: .soft)
            Text(title)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(MacPalette.primaryText(scheme))
            Text(detail)
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 320)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
