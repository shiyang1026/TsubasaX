import SwiftUI

struct MacCard<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.colorSchemeContrast) private var contrast
    private let padding: CGFloat
    private let cornerRadius: CGFloat
    private let content: Content

    init(padding: CGFloat = 16, cornerRadius: CGFloat = 14, @ViewBuilder content: () -> Content) {
        self.padding = padding
        self.cornerRadius = cornerRadius
        self.content = content()
    }

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)
        let top: Double = scheme == .dark ? 0.15 : 0.04
        let bottom: Double = scheme == .dark ? 0.04 : 0.09
        let base: Color = scheme == .dark ? .white : .black
        let boost: Double = contrast == .increased ? 2 : 1
        content
            .padding(padding)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MacPalette.cardSurface(scheme), in: shape)
            .overlay(
                shape.strokeBorder(
                    LinearGradient(
                        colors: [base.opacity(top * boost), base.opacity(bottom * boost)],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.75
                )
            )
            .shadow(color: scheme == .dark ? .clear : Color.black.opacity(0.035), radius: 8, y: 3)
    }
}

struct MacGlassPill<Content: View>: View {
    @Environment(\.colorScheme) private var scheme
    private let content: Content

    init(@ViewBuilder content: () -> Content) {
        self.content = content()
    }

    var body: some View {
        content
            .background(MacPalette.glassControlFill(scheme), in: Capsule())
            .overlay(
                Capsule().strokeBorder(
                    LinearGradient(
                        colors: [
                            Color.white.opacity(scheme == .dark ? 0.24 : 0.88),
                            Color.black.opacity(scheme == .dark ? 0.28 : 0.08),
                        ],
                        startPoint: .top,
                        endPoint: .bottom
                    ),
                    lineWidth: 0.8
                )
            )
            .shadow(color: Color.black.opacity(scheme == .dark ? 0.28 : 0.06), radius: 6, y: 2)
    }
}

struct MacSegmentMetrics {
    var fontSize: CGFloat = 12
    var horizontalPadding: CGFloat = 11
    var height: CGFloat = 24

    static let regular = MacSegmentMetrics()
    static let wide = MacSegmentMetrics(fontSize: 12, horizontalPadding: 12, height: 24)
    static let compact = MacSegmentMetrics(fontSize: 11.5, horizontalPadding: 10, height: 22)
    static let dense = MacSegmentMetrics(fontSize: 11.5, horizontalPadding: 9, height: 22)
}

struct MacGlassSegmented<Option: Hashable>: View {
    @Environment(\.colorScheme) private var scheme
    let options: [Option]
    let selection: Option
    var metrics: MacSegmentMetrics = .regular
    var isDisabled = false
    let title: (Option) -> String
    let onSelect: (Option) -> Void

    var body: some View {
        MacGlassPill {
            HStack(spacing: 2) {
                ForEach(options, id: \.self) { option in
                    chip(option)
                }
            }
            .padding(3)
        }
        .disabled(isDisabled)
    }

    private func chip(_ option: Option) -> some View {
        let selected = option == selection
        let selectedText: Color = scheme == .dark ? .white : MacPalette.primaryText(scheme)
        return Button {
            onSelect(option)
        } label: {
            Text(title(option))
                .font(.system(size: metrics.fontSize, weight: selected ? .semibold : .regular))
                .foregroundStyle(selected ? selectedText : MacPalette.secondaryText(scheme))
                .padding(.horizontal, metrics.horizontalPadding)
                .frame(height: metrics.height)
                .background(
                    selected ? (scheme == .dark ? Color.white.opacity(0.16) : Color.white) : .clear,
                    in: Capsule()
                )
                .shadow(color: selected && scheme != .dark ? Color.black.opacity(0.08) : .clear, radius: 2, y: 1)
                .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }
}

struct MacGlassIconButton: View {
    @Environment(\.colorScheme) private var scheme
    let systemImage: String
    let help: String
    var fontSize: CGFloat = 12
    var weight: Font.Weight = .medium
    var width: CGFloat = 28
    var isHighlighted = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: fontSize, weight: weight))
                .foregroundStyle(isHighlighted ? MacPalette.brand(scheme) : MacPalette.primaryText(scheme))
                .frame(width: width, height: 26)
                .contentShape(Rectangle())
        }
        .buttonStyle(MacPressableStyle())
        .help(help)
        .accessibilityLabel(help)
    }
}

struct MacGlassIconGroup<Content: View>: View {
    private let height: CGFloat
    private let horizontalPadding: CGFloat
    private let content: Content

    init(height: CGFloat = 30, horizontalPadding: CGFloat = 4, @ViewBuilder content: () -> Content) {
        self.height = height
        self.horizontalPadding = horizontalPadding
        self.content = content()
    }

    var body: some View {
        MacGlassPill {
            HStack(spacing: 4) {
                content
            }
            .padding(.horizontal, horizontalPadding)
            .frame(height: height)
        }
    }
}

struct MacSearchPill: View {
    @Environment(\.colorScheme) private var scheme
    let prompt: String
    @Binding var text: String
    var width: CGFloat = 168
    var showsShortcutHint = false
    var focus: FocusState<Bool>.Binding?

    var body: some View {
        HStack(spacing: 6) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            field
            if showsShortcutHint, text.isEmpty {
                Text("⌘F")
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
        }
        .padding(.horizontal, 10)
        .frame(width: width, height: 28)
        .background(MacPalette.glassControlFill(scheme), in: Capsule())
        .overlay(Capsule().strokeBorder(MacPalette.separator(scheme), lineWidth: 0.7))
    }

    @ViewBuilder
    private var field: some View {
        let base = TextField(prompt, text: $text)
            .textFieldStyle(.plain)
            .font(.system(size: 12))
            .foregroundStyle(MacPalette.primaryText(scheme))
        if let focus {
            base.focused(focus)
        } else {
            base
        }
    }
}

struct MacInlineSegmented<Option: Hashable>: View {
    @Environment(\.colorScheme) private var scheme
    let options: [Option]
    let selection: Option?
    var fillsWidth = false
    var isDisabled = false
    let title: (Option) -> String
    let onSelect: (Option) -> Void

    var body: some View {
        HStack(spacing: 2) {
            ForEach(options, id: \.self) { option in
                chip(option)
            }
        }
        .padding(2.5)
        .background(MacPalette.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        .disabled(isDisabled)
    }

    private func chip(_ option: Option) -> some View {
        let active = option == selection
        let activeText: Color = scheme == .dark ? .white : MacPalette.primaryText(scheme)
        let activeFill: Color = scheme == .dark ? MacPalette.brand(scheme).opacity(0.32) : .white
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        return Button {
            onSelect(option)
        } label: {
            Text(title(option))
                .font(.system(size: 11.5, weight: active ? .semibold : .regular))
                .foregroundStyle(active ? activeText : MacPalette.secondaryText(scheme))
                .padding(.horizontal, fillsWidth ? 0 : 10)
                .frame(maxWidth: fillsWidth ? .infinity : nil)
                .frame(height: 23)
                .background(active ? activeFill : .clear, in: shape)
                .shadow(color: active && scheme != .dark ? Color.black.opacity(0.06) : .clear, radius: 1.5, y: 1)
                .contentShape(shape)
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(active ? .isSelected : [])
    }
}

struct MacCapabilityTag: View {
    @Environment(\.colorScheme) private var scheme
    let text: String
    let tint: Color

    var body: some View {
        Text(text)
            .font(.system(size: 10.5, weight: .semibold))
            .foregroundStyle(tint)
            .padding(.horizontal, 6.5)
            .padding(.vertical, 2.5)
            .background(
                tint.opacity(scheme == .dark ? 0.18 : 0.11),
                in: RoundedRectangle(cornerRadius: 5, style: .continuous)
            )
    }
}

struct MacSwitchMetrics {
    var width: CGFloat
    var height: CGFloat
    var knob: CGFloat

    static let small = MacSwitchMetrics(width: 28, height: 16, knob: 12)
    static let large = MacSwitchMetrics(width: 36, height: 20, knob: 16)
}

struct MacToggleSwitch: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let label: String
    let isOn: Bool
    var metrics: MacSwitchMetrics = .small
    var onTint: Color?
    let onToggle: (Bool) -> Void

    var body: some View {
        Button {
            onToggle(!isOn)
        } label: {
            ZStack(alignment: isOn ? .trailing : .leading) {
                Capsule()
                    .fill(isOn ? (onTint ?? MacPalette.prominentFill(scheme)) : MacPalette.subtleFill(scheme))
                    .frame(width: metrics.width, height: metrics.height)
                Circle()
                    .fill(.white)
                    .frame(width: metrics.knob, height: metrics.knob)
                    .padding((metrics.height - metrics.knob) / 2)
                    .shadow(color: .black.opacity(0.16), radius: 1.5, y: 1)
            }
            .opacity(isEnabled ? 1 : 0.5)
            .animation(reduceMotion ? nil : .snappy(duration: 0.18), value: isOn)
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "开" : "关")
        .accessibilityAddTraits(.isToggle)
    }
}

struct MacPopupChip: View {
    @Environment(\.colorScheme) private var scheme
    let title: String

    var body: some View {
        HStack(spacing: 4) {
            Text(title)
                .font(.system(size: 12))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .lineLimit(1)
            Image(systemName: "chevron.up.chevron.down")
                .font(.system(size: 9))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
        }
        .padding(.horizontal, 8)
        .frame(height: 22)
        .background(MacPalette.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 6, style: .continuous))
        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
    }
}

struct MacLinkButton: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var fontSize: CGFloat = 12
    var weight: Font.Weight = .medium
    var chevronSize: CGFloat = 10
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 3) {
                Text(title)
                Image(systemName: "chevron.right")
                    .font(.system(size: chevronSize, weight: .semibold))
            }
            .font(.system(size: fontSize, weight: weight))
            .foregroundStyle(MacPalette.brand(scheme))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}

struct MacSmallButton: View {
    @Environment(\.colorScheme) private var scheme
    let title: String
    var systemImage: String?
    var role: ButtonRole?
    let action: () -> Void

    var body: some View {
        let isDestructive = role == .destructive
        let tint = isDestructive ? MacPalette.danger(scheme) : MacPalette.primaryText(scheme)
        let fill = isDestructive ? MacPalette.danger(scheme).opacity(0.12) : MacPalette.subtleFill(scheme)
        let shape = RoundedRectangle(cornerRadius: 6, style: .continuous)
        Button(role: role, action: action) {
            HStack(spacing: 4) {
                if let systemImage {
                    Image(systemName: systemImage)
                        .font(.system(size: 10.5, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(tint)
            .padding(.horizontal, 10)
            .frame(height: 24)
            .background(fill, in: shape)
            .contentShape(shape)
        }
        .buttonStyle(MacPressableStyle())
    }
}

struct MacCheckbox: View {
    @Environment(\.colorScheme) private var scheme
    let isOn: Bool
    let label: String
    let onToggle: (Bool) -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 3.5, style: .continuous)
        Button {
            onToggle(!isOn)
        } label: {
            ZStack {
                shape
                    .fill(isOn ? MacPalette.prominentFill(scheme) : Color.clear)
                    .overlay(
                        shape.strokeBorder(
                            isOn ? Color
                                .clear : (scheme == .dark ? Color.white.opacity(0.3) : Color.black.opacity(0.24)),
                            lineWidth: 1
                        )
                    )
                    .frame(width: 14, height: 14)
                if isOn {
                    Image(systemName: "checkmark")
                        .font(.system(size: 8.5, weight: .bold))
                        .foregroundStyle(.white)
                }
            }
            .frame(width: 18, height: 18)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(label)
        .accessibilityValue(isOn ? "已启用" : "已停用")
        .accessibilityAddTraits(.isToggle)
    }
}

struct MacPressableStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(configuration.isPressed ? 0.55 : 1)
    }
}
