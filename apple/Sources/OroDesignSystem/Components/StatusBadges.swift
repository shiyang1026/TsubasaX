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
                .frame(minWidth: 56, alignment: .center)
                .accessibilityLabel("正在测速")
        } else if let ms = delayMS {
            let tier = LatencyTier.classify(ms)
            let tint = OroPalette.latencyColor(for: tier, colorScheme: colorScheme)
            let label = ms > 0 ? "\(ms) ms" : "超时"
            HStack(spacing: 3) {
                Image(systemName: tier.symbolName)
                    .font(.caption2.weight(.semibold))
                    .accessibilityHidden(true)
                Text(label)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .contentTransition(.numericText())
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(ms > 0 ? "\(ms) 毫秒，\(tier.accessibilityDescription)" : tier.accessibilityDescription)
        } else {
            Text(isDisabled ? "连接后测速" : "测速")
                .font(.caption.weight(.medium))
                .foregroundStyle(isDisabled ? .tertiary : .secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(OroPalette.subtleFill, in: Capsule())
                .accessibilityLabel(isDisabled ? "连接代理后可测速" : "测试延迟")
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
            .background(tint.opacity(colorScheme == .dark ? 0.18 : 0.11), in: Capsule())
    }
}

public enum NoticeBannerStyle: Sendable {
    case info
    case warning
    case error
}

public struct OroNoticeBanner: View {
    @Environment(\.colorScheme) private var colorScheme
    private let style: NoticeBannerStyle
    private let title: String
    private let message: String
    private let actionTitle: String?
    private let action: (@MainActor () -> Void)?
    private let secondaryActionTitle: String?
    private let secondaryAction: (@MainActor () -> Void)?

    public init(
        style: NoticeBannerStyle,
        title: String,
        message: String,
        actionTitle: String? = nil,
        action: (@MainActor () -> Void)? = nil,
        secondaryActionTitle: String? = nil,
        secondaryAction: (@MainActor () -> Void)? = nil
    ) {
        self.style = style
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
        self.secondaryActionTitle = secondaryActionTitle
        self.secondaryAction = secondaryAction
    }

    public var body: some View {
        let tint = tintColor
        VStack(alignment: .leading, spacing: OroSpacing.sm) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: iconName)
                    .foregroundStyle(tint)
                    .font(.body.weight(.semibold))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 3) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    Text(message)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 0)
            }

            if actionTitle != nil || secondaryActionTitle != nil {
                ViewThatFits(in: .horizontal) {
                    HStack(spacing: OroSpacing.sm) {
                        actionButtons(tint: tint)
                    }
                    VStack(alignment: .leading, spacing: OroSpacing.sm) {
                        actionButtons(tint: tint)
                    }
                }
            }
        }
        .padding(.vertical, 2)
    }

    @ViewBuilder
    private func actionButtons(tint: Color) -> some View {
        if let actionTitle, let action {
            Button(actionTitle) {
                action()
            }
            .font(.footnote.weight(.semibold))
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .tint(tint)
        }
        if let secondaryActionTitle, let secondaryAction {
            Button(secondaryActionTitle) {
                secondaryAction()
            }
            .font(.footnote.weight(.medium))
            .buttonStyle(.bordered)
            .controlSize(.small)
        }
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
}
