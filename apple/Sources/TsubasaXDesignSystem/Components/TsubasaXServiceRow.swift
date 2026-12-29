import SwiftUI

public struct TsubasaXServiceRowActions: View {
    @Environment(\.colorScheme) private var colorScheme
    @State private var copyFeedbackCounter = 0

    private let openSymbol: String
    private let openAccessibilityLabel: String
    private let onOpen: (@MainActor () -> Void)?
    private let copySymbol: String
    private let copyAccessibilityLabel: String
    private let onCopy: (@MainActor () -> Void)?

    public init(
        openSymbol: String = "safari",
        openAccessibilityLabel: String = "在浏览器中打开",
        onOpen: (@MainActor () -> Void)? = nil,
        copySymbol: String = "doc.on.doc",
        copyAccessibilityLabel: String = "复制地址",
        onCopy: (@MainActor () -> Void)? = nil
    ) {
        self.openSymbol = openSymbol
        self.openAccessibilityLabel = openAccessibilityLabel
        self.onOpen = onOpen
        self.copySymbol = copySymbol
        self.copyAccessibilityLabel = copyAccessibilityLabel
        self.onCopy = onCopy
    }

    public var body: some View {
        HStack(spacing: 2) {
            if let onOpen {
                Button(action: onOpen) {
                    Image(systemName: openSymbol)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(TsubasaXPalette.brand(for: colorScheme))
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TsubasaXCardPressButtonStyle())
                .accessibilityLabel(openAccessibilityLabel)
            }

            if let onCopy {
                Button {
                    copyFeedbackCounter += 1
                    onCopy()
                } label: {
                    Image(systemName: copySymbol)
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(TsubasaXCardPressButtonStyle())
                .sensoryFeedback(.success, trigger: copyFeedbackCounter)
                .accessibilityLabel(copyAccessibilityLabel)
            }
        }
        .padding(.vertical, -8)
        .padding(.trailing, -8)
    }
}

public struct TsubasaXServiceRow<Trailing: View>: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    private let symbol: String
    private let symbolTint: Color
    private let title: String
    private let portLabel: String
    private let subtitle: String?
    private let trailing: Trailing

    public init(
        symbol: String,
        symbolTint: Color,
        title: String,
        port: Int,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.symbol = symbol
        self.symbolTint = symbolTint
        self.title = title
        // Format port via String(port) to avoid locale thousands separators like ":48,912".
        portLabel = ":\(String(port))"
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    public init(
        symbol: String,
        symbolTint: Color,
        title: String,
        portLabel: String,
        subtitle: String? = nil,
        @ViewBuilder trailing: () -> Trailing
    ) {
        self.symbol = symbol
        self.symbolTint = symbolTint
        self.title = title
        self.portLabel = portLabel
        self.subtitle = subtitle
        self.trailing = trailing()
    }

    public var body: some View {
        HStack(spacing: TsubasaXSpacing.md) {
            TsubasaXIconBadge(symbol, tint: symbolTint, size: 32, style: .soft)

            VStack(alignment: .leading, spacing: 3) {
                if dynamicTypeSize.isAccessibilitySize {
                    VStack(alignment: .leading, spacing: 4) {
                        titleText
                        portCapsule
                    }
                } else {
                    HStack(spacing: 6) {
                        titleText
                        portCapsule
                    }
                }

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .accessibilityElement(children: .combine)

            trailing
        }
        .padding(.vertical, 4)
        .frame(minHeight: 44)
    }

    private var titleText: some View {
        Text(title)
            .font(.subheadline.weight(.semibold))
            .foregroundStyle(.primary)
            .lineLimit(1)
    }

    private var portCapsule: some View {
        Text(portLabel)
            .font(.caption2.monospaced().weight(.semibold))
            .foregroundStyle(symbolTint)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(
                symbolTint.opacity(colorScheme == .dark ? 0.20 : 0.11),
                in: Capsule()
            )
            .fixedSize(horizontal: true, vertical: false)
    }
}

public extension TsubasaXServiceRow where Trailing == EmptyView {
    init(
        symbol: String,
        symbolTint: Color,
        title: String,
        port: Int,
        subtitle: String? = nil
    ) {
        self.init(symbol: symbol, symbolTint: symbolTint, title: title, port: port, subtitle: subtitle) {
            EmptyView()
        }
    }

    init(
        symbol: String,
        symbolTint: Color,
        title: String,
        portLabel: String,
        subtitle: String? = nil
    ) {
        self.init(symbol: symbol, symbolTint: symbolTint, title: title, portLabel: portLabel, subtitle: subtitle) {
            EmptyView()
        }
    }
}

public extension TsubasaXServiceRow where Trailing == TsubasaXServiceRowActions {
    init(
        symbol: String,
        symbolTint: Color,
        title: String,
        port: Int,
        subtitle: String? = nil,
        openSymbol: String = "safari",
        openAccessibilityLabel: String = "在浏览器中打开",
        onOpen: (@MainActor () -> Void)? = nil,
        copySymbol: String = "doc.on.doc",
        copyAccessibilityLabel: String = "复制地址",
        onCopy: (@MainActor () -> Void)? = nil
    ) {
        self.init(symbol: symbol, symbolTint: symbolTint, title: title, port: port, subtitle: subtitle) {
            TsubasaXServiceRowActions(
                openSymbol: openSymbol,
                openAccessibilityLabel: openAccessibilityLabel,
                onOpen: onOpen,
                copySymbol: copySymbol,
                copyAccessibilityLabel: copyAccessibilityLabel,
                onCopy: onCopy
            )
        }
    }

    init(
        symbol: String,
        symbolTint: Color,
        title: String,
        portLabel: String,
        subtitle: String? = nil,
        openSymbol: String = "safari",
        openAccessibilityLabel: String = "在浏览器中打开",
        onOpen: (@MainActor () -> Void)? = nil,
        copySymbol: String = "doc.on.doc",
        copyAccessibilityLabel: String = "复制地址",
        onCopy: (@MainActor () -> Void)? = nil
    ) {
        self.init(symbol: symbol, symbolTint: symbolTint, title: title, portLabel: portLabel, subtitle: subtitle) {
            TsubasaXServiceRowActions(
                openSymbol: openSymbol,
                openAccessibilityLabel: openAccessibilityLabel,
                onOpen: onOpen,
                copySymbol: copySymbol,
                copyAccessibilityLabel: copyAccessibilityLabel,
                onCopy: onCopy
            )
        }
    }
}
