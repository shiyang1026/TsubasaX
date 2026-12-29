import SwiftUI

public struct TsubasaXSectionActionButton: View {
    @Environment(\.colorScheme) private var colorScheme

    private let title: String?
    private let symbol: String
    private let isLoading: Bool
    private let isDisabled: Bool
    private let accessibilityLabelText: String
    private let action: @MainActor () -> Void

    public init(
        title: String? = nil,
        symbol: String = "arrow.clockwise",
        isLoading: Bool = false,
        isDisabled: Bool = false,
        accessibilityLabel: String,
        action: @escaping @MainActor () -> Void
    ) {
        self.title = title
        self.symbol = symbol
        self.isLoading = isLoading
        self.isDisabled = isDisabled
        accessibilityLabelText = accessibilityLabel
        self.action = action
    }

    public var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                if isLoading {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: symbol)
                        .font(.footnote.weight(.semibold))
                }
                if let title, !title.isEmpty {
                    Text(title)
                        .font(.caption.weight(.semibold))
                }
            }
            .foregroundStyle(isDisabled ? .secondary : TsubasaXPalette.brand(for: colorScheme))
            .padding(.horizontal, title == nil ? 0 : 10)
            .frame(minWidth: 44, minHeight: 44, alignment: title == nil ? .trailing : .center)
            .contentShape(Rectangle())
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .disabled(isLoading || isDisabled)
        .padding(.vertical, -10)
        .padding(.trailing, title == nil ? -8 : 0)
        .accessibilityLabel(accessibilityLabelText)
    }
}

public struct TsubasaXSectionHeader<Trailing: View>: View {
    @Environment(\.colorScheme) private var colorScheme

    private let title: String
    private let count: Int?
    private let subtitle: String?
    private let trailing: Trailing

    public init(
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

    public var body: some View {
        HStack(alignment: .center, spacing: TsubasaXSpacing.sm) {
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(title)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)

                    if let count {
                        Text("\(count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(
                                Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.06),
                                in: Capsule()
                            )
                    }
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: TsubasaXSpacing.sm)

            trailing
        }
    }
}

public extension TsubasaXSectionHeader where Trailing == EmptyView {
    init(_ title: String, count: Int? = nil, subtitle: String? = nil) {
        self.init(title, count: count, subtitle: subtitle) {
            EmptyView()
        }
    }
}

public extension TsubasaXSectionHeader where Trailing == TsubasaXSectionActionButton {
    init(
        _ title: String,
        count: Int? = nil,
        subtitle: String? = nil,
        actionTitle: String? = nil,
        actionSymbol: String = "arrow.clockwise",
        actionAccessibilityLabel: String,
        isLoading: Bool = false,
        isDisabled: Bool = false,
        action: @escaping @MainActor () -> Void
    ) {
        self.init(title, count: count, subtitle: subtitle) {
            TsubasaXSectionActionButton(
                title: actionTitle,
                symbol: actionSymbol,
                isLoading: isLoading,
                isDisabled: isDisabled,
                accessibilityLabel: actionAccessibilityLabel,
                action: action
            )
        }
    }
}
