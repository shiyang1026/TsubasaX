import SwiftUI
import TsubasaXShared

public struct TsubasaXSubscriptionUserInfoBar: View {
    @Environment(\.colorScheme) private var colorScheme
    private let userInfo: SubscriptionUserInfo
    private let now: Date

    public init(userInfo: SubscriptionUserInfo, now: Date = Date()) {
        self.userInfo = userInfo
        self.now = now
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            if let fraction = userInfo.usageFraction {
                ProgressView(value: fraction, total: 1.0)
                    .tint(quotaTint(fraction: fraction))
            }

            HStack(spacing: TsubasaXSpacing.sm) {
                if let usageLabel {
                    Text(usageLabel)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if let expiryBadge {
                    HStack(spacing: 3) {
                        if let symbol = expiryBadge.symbol {
                            Image(systemName: symbol)
                                .font(.caption2)
                                .accessibilityHidden(true)
                        }
                        Text(expiryBadge.text)
                            .font(.caption2.monospacedDigit().weight(expiryBadge.isUrgent ? .semibold : .regular))
                    }
                    .foregroundStyle(expiryBadge.tint)
                    .lineLimit(1)
                }
            }
        }
        .accessibilityElement(children: .combine)
    }

    private var usageLabel: String? {
        if userInfo.hasQuota {
            let used = ByteRateFormatter.formatDecimalBytes(userInfo.usedBytes)
            let total = ByteRateFormatter.formatDecimalBytes(userInfo.total)
            return "已用 \(used) / \(total)"
        }
        if userInfo.usedBytes > 0 {
            return "已用 \(ByteRateFormatter.formatDecimalBytes(userInfo.usedBytes))"
        }
        return nil
    }

    private struct ExpiryBadge {
        let text: String
        let symbol: String?
        let tint: Color
        let isUrgent: Bool
    }

    private var expiryBadge: ExpiryBadge? {
        guard let expire = userInfo.expire else { return nil }
        let formattedDate = expire.formatted(.iso8601.year().month().day())
        if userInfo.isExpired(at: now) {
            return ExpiryBadge(
                text: "已过期（\(formattedDate)）",
                symbol: "exclamationmark.triangle.fill",
                tint: TsubasaXPalette.danger(for: colorScheme),
                isUrgent: true
            )
        }
        if let days = userInfo.daysUntilExpiry(from: now), days <= 7 {
            let text = days <= 0 ? "今日到期" : "剩 \(days) 天到期"
            return ExpiryBadge(
                text: text,
                symbol: "clock.badge.exclamationmark",
                tint: TsubasaXPalette.warning(for: colorScheme),
                isUrgent: true
            )
        }
        return ExpiryBadge(
            text: "到期 \(formattedDate)",
            symbol: nil,
            tint: .secondary,
            isUrgent: false
        )
    }

    private func quotaTint(fraction: Double) -> Color {
        if fraction >= 0.95 {
            return TsubasaXPalette.danger(for: colorScheme)
        }
        if fraction >= 0.80 {
            return TsubasaXPalette.warning(for: colorScheme)
        }
        return TsubasaXPalette.brand(for: colorScheme)
    }
}
