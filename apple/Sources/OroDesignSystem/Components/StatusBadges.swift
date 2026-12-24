import OroShared
import SwiftUI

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
            let tint = OroPalette.latencyColor(for: tier, colorScheme: colorScheme)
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

public struct OroCapabilityBadge: View {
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
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(
                tint.opacity(colorScheme == .dark ? 0.20 : 0.12),
                in: RoundedRectangle(cornerRadius: OroRadius.badge, style: .continuous)
            )
    }
}

public enum NoticeBannerStyle: Sendable {
    case info
    case warning
    case error
}

// Single-row compact alert strip replacing multi-paragraph banners.
public struct OroCompactAlertStrip: View {
    @Environment(\.colorScheme) private var colorScheme
    private let style: NoticeBannerStyle
    private let title: String
    private let actionTitle: String?
    private let action: (@MainActor () -> Void)?
    private let dismissAction: (@MainActor () -> Void)?

    public init(
        style: NoticeBannerStyle,
        title: String,
        actionTitle: String? = nil,
        action: (@MainActor () -> Void)? = nil,
        dismissAction: (@MainActor () -> Void)? = nil
    ) {
        self.style = style
        self.title = title
        self.actionTitle = actionTitle
        self.action = action
        self.dismissAction = dismissAction
    }

    public var body: some View {
        let tint = tintColor
        HStack(spacing: OroSpacing.sm) {
            Image(systemName: iconName)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(tint)
                .accessibilityHidden(true)

            Text(title)
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .lineLimit(2)
                .frame(maxWidth: .infinity, alignment: .leading)

            if let actionTitle, let action {
                Button {
                    action()
                } label: {
                    Text(actionTitle)
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(actionFillColor, in: Capsule())
                        .frame(minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
            }

            if let dismissAction {
                Button {
                    dismissAction()
                } label: {
                    Image(systemName: "xmark")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.trailing, -10)
                .accessibilityLabel("关闭提示")
            }
        }
        .padding(.horizontal, 14)
        .padding(.vertical, 4)
        .background(
            tint.opacity(colorScheme == .dark ? 0.16 : 0.10),
            in: RoundedRectangle(cornerRadius: OroRadius.tile, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: OroRadius.tile, style: .continuous)
                .strokeBorder(tint.opacity(0.26), lineWidth: 0.5)
        )
    }

    private var iconName: String {
        switch style {
        case .info:
            return "info.circle.fill"
        case .warning:
            return "exclamationmark.triangle.fill"
        case .error:
            return "xmark.octagon.fill"
        }
    }

    private var tintColor: Color {
        switch style {
        case .info:
            return OroPalette.transitioning(for: colorScheme)
        case .warning:
            return OroPalette.warning(for: colorScheme)
        case .error:
            return OroPalette.danger(for: colorScheme)
        }
    }

    private var actionFillColor: Color {
        switch style {
        case .info:
            return OroPalette.badgeBlue(for: colorScheme)
        case .warning:
            return OroPalette.badgeOrange(for: colorScheme)
        case .error:
            return OroPalette.badgeRed(for: colorScheme)
        }
    }
}
