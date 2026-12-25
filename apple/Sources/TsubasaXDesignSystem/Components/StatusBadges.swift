import SwiftUI
import TsubasaXShared

public struct LatencyBadgeView: View {
    @Environment(\.colorScheme) private var colorScheme
    private let delayMS: Int?
    private let isTesting: Bool
    private let isDisabled: Bool

    public init(delayMS: Int?, isTesting: Bool = false, isDisabled: Bool = false) {
        self.delayMS = delayMS
        self.isTesting = isTesting
        self.isDisabled = isDisabled
    }

    public var body: some View {
        if isTesting {
            ProgressView()
                .controlSize(.small)
                .frame(minWidth: 44, alignment: .trailing)
                .accessibilityLabel("测速中")
        } else if let ms = delayMS {
            let tier = LatencyTier.classify(ms)
            let tint = TsubasaXPalette.latencyColor(for: tier, colorScheme: colorScheme)
            let label = ms > 0 ? "\(ms) ms" : "超时"
            Text(label)
                .font(.caption.monospacedDigit().weight(.semibold))
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .accessibilityLabel(ms > 0 ? "\(ms) 毫秒，\(tier.accessibilityDescription)" : "超时")
        } else {
            Text(isDisabled ? "—" : "测速")
                .font(.caption.weight(.medium))
                .foregroundStyle(isDisabled ? .tertiary : .secondary)
                .accessibilityLabel(isDisabled ? "未测速" : "测试延迟")
        }
    }
}

public struct TsubasaXCapabilityBadge: View {
    @Environment(\.colorScheme) private var colorScheme
    private let title: String
    private let tint: Color

    public init(_ title: String, tint: Color = .secondary) {
        self.title = title
        self.tint = tint
    }

    public var body: some View {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(tint)
            .lineLimit(1)
            .fixedSize(horizontal: true, vertical: false)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                tint.opacity(colorScheme == .dark ? 0.20 : 0.12),
                in: RoundedRectangle(cornerRadius: TsubasaXRadius.badge, style: .continuous)
            )
    }
}

public enum NoticeBannerStyle: Sendable {
    case info
    case warning
    case error

    var accessibilityPrefix: String {
        switch self {
        case .info:
            return "提示"
        case .warning:
            return "警告"
        case .error:
            return "错误"
        }
    }
}

// L3 unified action card: matches TsubasaXSurfaceCard elevation & hairline without loud tinted boxes.
public struct TsubasaXActionBannerCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let style: NoticeBannerStyle
    private let symbol: String?
    private let title: String
    private let detail: String?
    private let actionTitle: String?
    private let action: (@MainActor () -> Void)?
    private let dismissAction: (@MainActor () -> Void)?

    public init(
        style: NoticeBannerStyle,
        symbol: String? = nil,
        title: String,
        detail: String? = nil,
        actionTitle: String? = nil,
        action: (@MainActor () -> Void)? = nil,
        dismissAction: (@MainActor () -> Void)? = nil
    ) {
        self.style = style
        self.symbol = symbol
        self.title = title
        self.detail = detail
        self.actionTitle = actionTitle
        self.action = action
        self.dismissAction = dismissAction
    }

    private var hasTrailingControls: Bool {
        (actionTitle != nil && action != nil) || dismissAction != nil
    }

    public var body: some View {
        TsubasaXSurfaceCard(padding: 13) {
            if dynamicTypeSize.isAccessibilitySize {
                VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                    HStack(alignment: .top, spacing: TsubasaXSpacing.md) {
                        TsubasaXIconBadge(resolvedSymbol, tint: badgeTint, size: 30)
                        textBlock(lineLimit: nil)
                    }
                    if hasTrailingControls {
                        HStack(spacing: TsubasaXSpacing.sm) {
                            actionButton(compact: false)
                            Spacer(minLength: 0)
                            dismissButton(compact: false)
                        }
                    }
                }
            } else {
                HStack(spacing: TsubasaXSpacing.md) {
                    TsubasaXIconBadge(resolvedSymbol, tint: badgeTint, size: 30)
                    textBlock(lineLimit: 2)
                    actionButton(compact: true)
                    dismissButton(compact: true)
                }
            }
        }
    }

    private func textBlock(lineLimit: Int?) -> some View {
        let combinedLabel = if let detail, !detail.isEmpty {
            "\(style.accessibilityPrefix)：\(title)，\(detail)"
        } else {
            "\(style.accessibilityPrefix)：\(title)"
        }
        return VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(lineLimit)

            if let detail, !detail.isEmpty {
                Text(detail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(lineLimit)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel(combinedLabel)
    }

    @ViewBuilder
    private func actionButton(compact: Bool) -> some View {
        if let actionTitle, let action {
            Button {
                action()
            } label: {
                Text(actionTitle)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: true, vertical: false)
                    .padding(.horizontal, 12)
                    .padding(.vertical, 7)
                    .background(
                        Color.primary.opacity(colorScheme == .dark ? 0.13 : 0.07),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule().strokeBorder(
                            Color.primary.opacity(contrast == .increased ? 0.35 : 0),
                            lineWidth: contrast == .increased ? 1 : 0
                        )
                    )
                    .frame(minWidth: 44, minHeight: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, compact ? -8 : 0)
        }
    }

    @ViewBuilder
    private func dismissButton(compact: Bool) -> some View {
        if let dismissAction {
            Button {
                dismissAction()
            } label: {
                Image(systemName: "xmark")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, compact ? -8 : 0)
            .padding(.trailing, compact ? -10 : 0)
            .accessibilityLabel("关闭提示")
        }
    }

    private var resolvedSymbol: String {
        if let symbol, !symbol.isEmpty {
            return symbol
        }
        switch style {
        case .info:
            return "info.circle.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .error:
            return "xmark.octagon.fill"
        }
    }

    private var badgeTint: Color {
        switch style {
        case .info:
            return TsubasaXPalette.badgeBlue(for: colorScheme)
        case .warning:
            return TsubasaXPalette.badgeOrange(for: colorScheme)
        case .error:
            return TsubasaXPalette.badgeRed(for: colorScheme)
        }
    }
}

// Unified inline validation / status row for Forms and Sheets.
public struct TsubasaXInlineNoticeRow: View {
    @Environment(\.colorScheme) private var colorScheme
    private let style: NoticeBannerStyle
    private let message: String

    public init(style: NoticeBannerStyle = .error, message: String) {
        self.style = style
        self.message = message
    }

    public var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: symbolName)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(accentColor)
                .padding(.top, 1)
                .accessibilityHidden(true)

            Text(message)
                .font(.footnote)
                .foregroundStyle(style == .error ? accentColor : .secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(style.accessibilityPrefix)：\(message)")
    }

    private var symbolName: String {
        switch style {
        case .info:
            return "info.circle.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .error:
            return "exclamationmark.circle.fill"
        }
    }

    private var accentColor: Color {
        switch style {
        case .info:
            return TsubasaXPalette.transitioning(for: colorScheme)
        case .warning:
            return TsubasaXPalette.warning(for: colorScheme)
        case .error:
            return TsubasaXPalette.danger(for: colorScheme)
        }
    }
}

// L2 floating pill toast: uses native iOS 26 interactive Liquid Glass in the floating
// functional layer with standard material and opaque reduced-transparency fallbacks.
public struct TsubasaXFloatingToast: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceTransparency) private var reduceTransparency
    @Environment(\.colorSchemeContrast) private var contrast

    private let toast: TsubasaXToastItem
    private let onDismiss: @MainActor () -> Void

    public init(toast: TsubasaXToastItem, onDismiss: @escaping @MainActor () -> Void) {
        self.toast = toast
        self.onDismiss = onDismiss
    }

    public var body: some View {
        pillSurface
            .contentShape(Capsule())
            .onTapGesture { onDismiss() }
            .gesture(
                DragGesture(minimumDistance: 12)
                    .onEnded { value in
                        if value.translation.height < -14 {
                            onDismiss()
                        }
                    }
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(toast.message)
            .accessibilityHint("轻点或向上轻扫关闭")
            .accessibilityAction(named: "关闭") {
                onDismiss()
            }
    }

    private var pillLabel: some View {
        HStack(spacing: 8) {
            Image(systemName: symbolName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(iconColor)
                .accessibilityHidden(true)

            Text(toast.message)
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .multilineTextAlignment(.leading)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
        .frame(minHeight: 44)
    }

    @ViewBuilder
    private var pillSurface: some View {
        if reduceTransparency {
            let opaqueSurface = colorScheme == .dark
                ? Color(red: 0.118, green: 0.133, blue: 0.161)
                : Color.white
            let borderOpacity = contrast == .increased
                ? (colorScheme == .dark ? 0.40 : 0.32)
                : (colorScheme == .dark ? 0.22 : 0.14)
            pillLabel
                .background(opaqueSurface, in: Capsule())
                .overlay(
                    Capsule().strokeBorder(
                        (colorScheme == .dark ? Color.white : Color.black).opacity(borderOpacity),
                        lineWidth: contrast == .increased ? 1.5 : 1
                    )
                )
                .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.14), radius: 14, y: 6)
        } else {
            #if compiler(>=6.2) && (os(iOS) || os(macOS))
            if #available(iOS 26, macOS 26, *) {
                pillLabel
                    .glassEffect(.regular.interactive(), in: .capsule)
            } else {
                fallbackMaterialPill
            }
            #else
            fallbackMaterialPill
            #endif
        }
    }

    private var fallbackMaterialPill: some View {
        pillLabel
            .background(.regularMaterial, in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    colorScheme == .dark
                        ? Color.white.opacity(contrast == .increased ? 0.28 : 0.16)
                        : Color.black.opacity(contrast == .increased ? 0.20 : 0.08),
                    lineWidth: contrast == .increased ? 1 : 0.5
                )
            )
            .shadow(color: .black.opacity(colorScheme == .dark ? 0.35 : 0.12), radius: 14, y: 6)
    }

    private var symbolName: String {
        switch toast.style {
        case .success:
            return "checkmark.circle.fill"
        case .info:
            return "info.circle.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .error:
            return "xmark.circle.fill"
        }
    }

    private var iconColor: Color {
        switch toast.style {
        case .success:
            return TsubasaXPalette.connected(for: colorScheme)
        case .info:
            return TsubasaXPalette.transitioning(for: colorScheme)
        case .warning:
            return TsubasaXPalette.warning(for: colorScheme)
        case .error:
            return TsubasaXPalette.danger(for: colorScheme)
        }
    }
}
