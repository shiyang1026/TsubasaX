import OroShared
import SwiftUI

// Surge 6 inspired Route & Link card: mode menu, outbound picker, 3-node topology bar, and compact link stats.
public struct OroRouteTopologyCard: View {
    @Environment(\.colorScheme) private var colorScheme

    private let isActive: Bool
    private let outboundMode: OutboundMode
    private let outboundLabel: String
    private let resolvedNodeName: String
    private let telemetry: TsubasaOutboundTelemetry?
    private let linkHealth: LinkHealthStatus
    private let memoryStats: MemoryStatsSnapshot
    private let enableIPv6: Bool
    private let onSelectMode: @MainActor (OutboundMode) -> Void
    private let onOpenOutboundPicker: @MainActor () -> Void
    private let onSpeedTest: @MainActor () -> Void

    public init(
        isActive: Bool,
        outboundMode: OutboundMode,
        outboundLabel: String,
        resolvedNodeName: String,
        telemetry: TsubasaOutboundTelemetry?,
        linkHealth: LinkHealthStatus = .healthy,
        memoryStats: MemoryStatsSnapshot,
        enableIPv6: Bool,
        onSelectMode: @escaping @MainActor (OutboundMode) -> Void,
        onOpenOutboundPicker: @escaping @MainActor () -> Void,
        onSpeedTest: @escaping @MainActor () -> Void
    ) {
        self.isActive = isActive
        self.outboundMode = outboundMode
        self.outboundLabel = outboundLabel
        self.resolvedNodeName = resolvedNodeName
        self.telemetry = telemetry
        self.linkHealth = linkHealth
        self.memoryStats = memoryStats
        self.enableIPv6 = enableIPv6
        self.onSelectMode = onSelectMode
        self.onOpenOutboundPicker = onOpenOutboundPicker
        self.onSpeedTest = onSpeedTest
    }

    public var body: some View {
        OroSurfaceCard {
            VStack(alignment: .leading, spacing: OroSpacing.md) {
                headerRow
                selectorRow
                topologyStrip
                compactFooterRow
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: OroSpacing.sm) {
            Text("网络与路由")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            if let badge = channelTag {
                OroCapabilityBadge(badge.title, tint: badge.color)
            }
            if enableIPv6 {
                OroCapabilityBadge("IPv6")
            }

            Spacer()

            Button(action: onSpeedTest) {
                Image(systemName: "speedometer")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isActive ? OroPalette.downloadChart(for: colorScheme) : .secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .padding(.vertical, -10)
            .padding(.trailing, -8)
            .disabled(!isActive)
            .accessibilityLabel("测试默认出口延迟")
        }
    }

    private var selectorRow: some View {
        HStack(alignment: .top, spacing: OroSpacing.lg) {
            Menu {
                ForEach(OutboundMode.allCases) { mode in
                    Button {
                        onSelectMode(mode)
                    } label: {
                        if mode == outboundMode {
                            Label(mode.displayTitle, systemImage: "checkmark")
                        } else {
                            Text(mode.displayTitle)
                        }
                    }
                }
            } label: {
                VStack(alignment: .leading, spacing: 4) {
                    Text("出站模式")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Text(outboundMode.displayTitle)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.down")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button(action: onOpenOutboundPicker) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("默认出口")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 4) {
                        Text(outboundLabel)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        Image(systemName: "chevron.right")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.tertiary)
                    }
                }
                .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        }
    }

    private var topologyStrip: some View {
        let primaryTint: Color = if !isActive {
            .secondary.opacity(0.28)
        } else if linkHealth.isDegraded {
            OroPalette.warning(for: colorScheme)
        } else {
            OroPalette.downloadChart(for: colorScheme)
        }
        let remoteTint: Color = if !isActive {
            .secondary.opacity(0.24)
        } else if linkHealth.isDegraded {
            OroPalette.warning(for: colorScheme).opacity(0.75)
        } else if colorScheme == .dark {
            Color(red: 0.251, green: 0.541, blue: 0.996)
        } else {
            Color(red: 0.145, green: 0.388, blue: 0.922)
        }
        let rttLabel = formattedRTT

        return VStack(spacing: 7) {
            HStack(spacing: 0) {
                Circle()
                    .fill(isActive ? Color.primary : .secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                Rectangle()
                    .fill(primaryTint)
                    .frame(height: 2)
                Circle()
                    .strokeBorder(primaryTint, lineWidth: 2)
                    .background(Circle().fill(OroPalette.cardSurface(for: colorScheme)))
                    .frame(width: 10, height: 10)
                Rectangle()
                    .fill(remoteTint)
                    .frame(height: 2)
                Circle()
                    .strokeBorder(remoteTint, lineWidth: 2)
                    .background(Circle().fill(OroPalette.cardSurface(for: colorScheme)))
                    .frame(width: 8, height: 8)
            }

            HStack(spacing: 6) {
                Text("本机")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                Text(midHopLabel(rtt: rttLabel))
                    .font(.caption2.monospacedDigit().weight(.medium))
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Text("互联网")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(.top, 2)
        .accessibilityElement(children: .combine)
    }

    private var compactFooterRow: some View {
        HStack(spacing: 8) {
            Text(lossSummary)
                .foregroundStyle(lossColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            Text(memorySummary)
                .foregroundStyle(memoryColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

extension OroRouteTopologyCard {
    private var formattedRTT: String? {
        guard isActive, let rtt = telemetry?.rttMS, rtt > 0 else { return nil }
        return String(format: "%.0f ms", rtt)
    }

    private func midHopLabel(rtt: String?) -> String {
        let node = resolvedNodeName.isEmpty ? outboundLabel : resolvedNodeName
        if let rtt {
            return "\(node) · \(rtt)"
        }
        return node
    }

    private var lossSummary: String {
        guard isActive else { return "未连接" }
        guard let telemetry else {
            return (outboundMode == .direct || resolvedNodeName == "直连") ? "直连模式" : "链路已建立"
        }
        let loss = String(format: "%.1f%%", telemetry.lossRate * 100)
        if telemetry.fecEnabled {
            let fec = String(format: "%.1f%%", telemetry.fecRepairRate * 100)
            return "丢包 \(loss) · 纠错 \(fec)"
        }
        return "丢包 \(loss) · \(telemetry.secured ? "已加密" : "握手中")"
    }

    private var lossColor: Color {
        guard isActive else { return .secondary }
        if linkHealth.hasElevatedLoss {
            return OroPalette.warning(for: colorScheme)
        }
        return .secondary
    }

    private var memorySummary: String {
        guard isActive, memoryStats.processFootprint > 0 else { return "内存 —" }
        let used = ByteRateFormatter.formatBytes(memoryStats.processFootprint)
        return "内存 \(used) / \(OroConstants.extensionMemoryHardLimitMiB) MiB"
    }

    private var memoryColor: Color {
        guard isActive else { return .secondary }
        if memoryStats.processFootprint >= UInt64(OroConstants.extensionMemoryCriticalBytes) {
            return OroPalette.danger(for: colorScheme)
        }
        if memoryStats.processFootprint >= UInt64(OroConstants.extensionMemoryWarningBytes) {
            return OroPalette.warning(for: colorScheme)
        }
        return .secondary
    }

    private var channelTag: (title: String, color: Color)? {
        guard isActive, let telemetry else { return nil }
        if telemetry.quiesced {
            return ("休眠", .secondary)
        }
        if telemetry.activeTransport == "faketcp" {
            return ("伪装", OroPalette.transitioning(for: colorScheme))
        }
        switch telemetry.channelMode {
        case "idle":
            return ("空闲", .secondary)
        case "udp_streams_bbr", "udp_packet":
            return ("UDP", OroPalette.connected(for: colorScheme))
        case "tcp_tls", "tcp":
            return ("兼容", OroPalette.warning(for: colorScheme))
        default:
            return nil
        }
    }
}

// Egern / Surge style Policy Group Card and 2-column Node Grid Tile.
public struct OroPolicyGroupCard: View {
    @Environment(\.colorScheme) private var colorScheme
    private let title: String
    private let chainText: String
    private let typeLabel: String
    private let delayMS: Int?
    private let isCustom: Bool

    public init(
        title: String,
        chainText: String,
        typeLabel: String,
        delayMS: Int? = nil,
        isCustom: Bool = false
    ) {
        self.title = title
        self.chainText = chainText
        self.typeLabel = typeLabel
        self.delayMS = delayMS
        self.isCustom = isCustom
    }

    public var body: some View {
        OroSurfaceCard(padding: 15) {
            HStack(spacing: OroSpacing.md) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if isCustom {
                            OroCapabilityBadge("自定义", tint: OroPalette.brand(for: colorScheme))
                        }
                    }
                    Text(chainText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: OroSpacing.sm)

                VStack(alignment: .trailing, spacing: 3) {
                    if let delayMS {
                        LatencyBadgeView(delayMS: delayMS)
                    } else {
                        Text(typeLabel)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.tertiary)
                    }
                }

                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
                    .accessibilityHidden(true)
            }
        }
    }
}

public struct OroNodeGridTile: View {
    @Environment(\.colorScheme) private var colorScheme
    private let name: String
    private let subtitle: String
    private let delayMS: Int?
    private let isTesting: Bool
    private let isSelected: Bool
    private let isDisabled: Bool

    public init(
        name: String,
        subtitle: String,
        delayMS: Int?,
        isTesting: Bool,
        isSelected: Bool,
        isDisabled: Bool
    ) {
        self.name = name
        self.subtitle = subtitle
        self.delayMS = delayMS
        self.isTesting = isTesting
        self.isSelected = isSelected
        self.isDisabled = isDisabled
    }

    public var body: some View {
        let brand = OroPalette.brand(for: colorScheme)
        VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 6) {
                Text(name)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                    .lineLimit(1)
                Spacer(minLength: 2)
                if isSelected {
                    Image(systemName: "checkmark.circle.fill")
                        .font(.caption.weight(.bold))
                        .foregroundStyle(brand)
                }
            }

            HStack {
                Text(subtitle)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 4)
                LatencyBadgeView(delayMS: delayMS, isTesting: isTesting, isDisabled: isDisabled)
                    .fixedSize(horizontal: true, vertical: false)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            isSelected
                ? brand.opacity(colorScheme == .dark ? 0.16 : 0.10)
                : OroPalette.cardSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: OroRadius.tile, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: OroRadius.tile, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? brand
                        : (colorScheme == .dark ? Color.white.opacity(0.06) : Color.black.opacity(0.05)),
                    lineWidth: isSelected ? 1.5 : 0.5
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
