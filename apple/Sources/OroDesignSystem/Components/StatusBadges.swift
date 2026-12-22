import OroShared
import SwiftUI

public struct StatusPillView: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isPulsing = false
    private let state: ConnectionLifecycleState
    private let isTCPFallback: Bool

    public init(state: ConnectionLifecycleState, isTCPFallback: Bool = false) {
        self.state = state
        self.isTCPFallback = isTCPFallback
    }

    public var body: some View {
        let tint = OroPalette.statusColor(for: state, colorScheme: colorScheme)
        let isBusy = state == .connecting || state == .authorizing || state == .recovering
        HStack(spacing: 6) {
            Circle()
                .fill(tint)
                .frame(width: 8, height: 8)
                .opacity(isPulsing ? 0.35 : 1)
                .onChange(of: isBusy, initial: true) { _, busy in
                    if busy, !reduceMotion {
                        withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) {
                            isPulsing = true
                        }
                    } else {
                        withAnimation(reduceMotion ? nil : .default) {
                            isPulsing = false
                        }
                    }
                }
            Text(state.displayTitle(isTCPFallback: isTCPFallback))
                .font(.footnote.weight(.medium))
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 5)
        .background(tint.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

public struct LatencyBadgeView: View {
    @Environment(\.colorScheme) private var colorScheme
    private let delayMS: Int?
    private let isTesting: Bool

    public init(delayMS: Int?, isTesting: Bool = false) {
        self.delayMS = delayMS
        self.isTesting = isTesting
    }

    public var body: some View {
        if isTesting {
            ProgressView()
                .controlSize(.small)
                .frame(minWidth: 48, alignment: .center)
        } else if let ms = delayMS {
            let tier = LatencyTier.classify(ms)
            let tint = OroPalette.latencyColor(for: tier, colorScheme: colorScheme)
            let label = ms > 0 ? "\(ms) ms" : "超时"
            Text(label)
                .font(.caption.monospacedDigit().weight(.medium))
                .foregroundStyle(tint)
                .contentTransition(.numericText())
                .frame(minWidth: 44, alignment: .center)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(tint.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
        } else {
            Text("测速")
                .font(.caption.weight(.medium))
                .foregroundStyle(.secondary)
                .frame(minWidth: 44, alignment: .center)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(colorScheme == .dark ? 0.16 : 0.10), in: Capsule())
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

    public init(
        style: NoticeBannerStyle,
        title: String,
        message: String,
        actionTitle: String? = nil,
        action: (@MainActor () -> Void)? = nil
    ) {
        self.style = style
        self.title = title
        self.message = message
        self.actionTitle = actionTitle
        self.action = action
    }

    public var body: some View {
        let tint = tintColor
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: iconName)
                    .foregroundStyle(tint)
                    .font(.body.weight(.semibold))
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
            if let actionTitle, let action {
                Button(actionTitle) {
                    action()
                }
                .font(.footnote.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
                .tint(tint)
            }
        }
        .padding(.vertical, 4)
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
            return OroPalette.uploadChart(for: colorScheme)
        case .warning:
            return OroPalette.accent(for: colorScheme)
        case .error:
            return OroPalette.errorColor(for: colorScheme)
        }
    }
}
