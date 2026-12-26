import SwiftUI
import TsubasaXShared

// Streamlined link topology card: semantic RTT center halo ring, speedtest trigger, and L1/L2 link stats.
public struct TsubasaXRouteTopologyCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDetailsExpanded = false

    private let isActive: Bool
    private let outboundMode: OutboundMode
    private let outboundLabel: String
    private let resolvedNodeName: String
    private let telemetry: TsubasaOutboundTelemetry?
    private let linkHealth: LinkHealthStatus
    private let memoryStats: MemoryStatsSnapshot
    private let showMemoryLimit: Bool
    private let onSpeedTest: @MainActor () -> Void

    public init(
        isActive: Bool,
        outboundMode: OutboundMode,
        outboundLabel: String,
        resolvedNodeName: String,
        telemetry: TsubasaOutboundTelemetry?,
        linkHealth: LinkHealthStatus = .healthy,
        memoryStats: MemoryStatsSnapshot = MemoryStatsSnapshot(),
        showMemoryLimit: Bool = true,
        onSpeedTest: @escaping @MainActor () -> Void
    ) {
        self.isActive = isActive
        self.outboundMode = outboundMode
        self.outboundLabel = outboundLabel
        self.resolvedNodeName = resolvedNodeName
        self.telemetry = telemetry
        self.linkHealth = linkHealth
        self.memoryStats = memoryStats
        self.showMemoryLimit = showMemoryLimit
        self.onSpeedTest = onSpeedTest
    }

    public var body: some View {
        TsubasaXSurfaceCard {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                headerRow
                topologyStrip
                compactFooterRow
                if isActive, isDetailsExpanded, let telemetry {
                    TsubasaXLinkTelemetryDetailsView(telemetry: telemetry)
                        .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: TsubasaXSpacing.sm) {
            Text("链路拓扑")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)

            Spacer()

            if isActive, telemetry != nil {
                Button {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.16) : .snappy(duration: 0.24)) {
                        isDetailsExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(isDetailsExpanded ? "收起指标" : "协议指标")
                            .font(.caption.weight(.medium))
                        Image(systemName: isDetailsExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.semibold))
                    }
                    .foregroundStyle(.secondary)
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
                .accessibilityLabel(isDetailsExpanded ? "收起协议指标" : "展开协议指标")
            }

            Button(action: onSpeedTest) {
                Image(systemName: "speedometer")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isActive ? TsubasaXPalette.brand(for: colorScheme) : .secondary)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(TsubasaXCardPressButtonStyle())
            .padding(.vertical, -10)
            .padding(.trailing, -8)
            .disabled(!isActive)
            .accessibilityLabel("测试默认出口延迟")
        }
    }

    private var topologyStrip: some View {
        let localTint: Color = if !isActive {
            .secondary.opacity(0.28)
        } else if linkHealth.isDegraded {
            TsubasaXPalette.warning(for: colorScheme)
        } else {
            TsubasaXPalette.downloadChart(for: colorScheme)
        }
        let remoteTint: Color = if !isActive {
            .secondary.opacity(0.24)
        } else if linkHealth.isDegraded {
            TsubasaXPalette.warning(for: colorScheme).opacity(0.75)
        } else {
            TsubasaXPalette.brand(for: colorScheme)
        }
        let centerTint = centerNodeTint

        return VStack(spacing: 8) {
            HStack(spacing: 0) {
                Circle()
                    .fill(isActive ? Color.primary : .secondary.opacity(0.45))
                    .frame(width: 8, height: 8)
                Rectangle()
                    .fill(localTint)
                    .frame(height: 2)
                ZStack {
                    if isActive {
                        Circle()
                            .fill(centerTint.opacity(0.22))
                            .frame(width: 18, height: 18)
                    }
                    Circle()
                        .strokeBorder(centerTint, lineWidth: 2)
                        .background(Circle().fill(TsubasaXPalette.cardSurface(for: colorScheme)))
                        .frame(width: 10, height: 10)
                }
                .frame(width: 18, height: 18)
                Rectangle()
                    .fill(remoteTint)
                    .frame(height: 2)
                Circle()
                    .strokeBorder(remoteTint, lineWidth: 2)
                    .background(Circle().fill(TsubasaXPalette.cardSurface(for: colorScheme)))
                    .frame(width: 8, height: 8)
            }

            HStack(spacing: 6) {
                Text("本机")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
                Spacer(minLength: 4)
                HStack(spacing: 4) {
                    Text(midHopChainLabel)
                        .foregroundStyle(isActive ? .primary : .secondary)
                    if let rtt = formattedRTT {
                        Text("· \(rtt)")
                            .foregroundStyle(centerTint)
                    }
                }
                .fontWeight(.medium)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
                Spacer(minLength: 4)
                Text("互联网")
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: true, vertical: false)
            }
            .font(.caption2.monospacedDigit())
        }
        .accessibilityElement(children: .combine)
    }

    private var compactFooterRow: some View {
        HStack(spacing: 8) {
            Text(lossSummary)
                .foregroundStyle(lossColor)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 4)
            if showMemoryLimit {
                Text(memorySummary)
                    .foregroundStyle(memoryColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

extension TsubasaXRouteTopologyCard {
    private var centerNodeTint: Color {
        guard isActive else { return .secondary.opacity(0.32) }
        if linkHealth.isDegraded {
            return TsubasaXPalette.warning(for: colorScheme)
        }
        if let rtt = telemetry?.rttMS, rtt > 0 {
            let tier = LatencyTier.classify(Int(rtt.rounded()))
            return TsubasaXPalette.latencyColor(for: tier, colorScheme: colorScheme)
        }
        return TsubasaXPalette.connected(for: colorScheme)
    }

    private var formattedRTT: String? {
        guard isActive, let rtt = telemetry?.rttMS, rtt > 0 else { return nil }
        return String(format: "%.0f ms", rtt)
    }

    private var midHopChainLabel: String {
        let resolved = resolvedNodeName.isEmpty ? outboundLabel : resolvedNodeName
        if !outboundLabel.isEmpty, resolved != outboundLabel {
            return "\(outboundLabel) › \(resolved)"
        }
        return resolved
    }

    private var lossSummary: String {
        guard isActive else { return "未连接" }
        guard let telemetry else {
            return (outboundMode == .direct || resolvedNodeName == "直连") ? "直连模式" : "链路已建立"
        }
        let loss = String(format: "%.1f%%", telemetry.lossRate * 100)
        var parts = ["丢包 \(loss)"]
        if telemetry.fecEnabled {
            let label = telemetry.harqEnabled ? "HARQ" : "纠错"
            parts.append("\(label) \(String(format: "%.1f%%", telemetry.fecRepairRate * 100))")
        }
        if telemetry.btlBwMbps > 0 {
            parts.append(TsubasaTelemetryFormatter.bandwidth(telemetry.btlBwMbps))
        }
        if telemetry.fallbackActive || telemetry.fallbackCount > 0 {
            parts.append("回退 \(telemetry.fallbackCount)")
        } else if !telemetry.fecEnabled, telemetry.btlBwMbps <= 0 {
            parts.append(telemetry.secured ? "已加密" : "握手中")
        }
        return parts.joined(separator: " · ")
    }

    private var lossColor: Color {
        guard isActive else { return .secondary }
        if linkHealth.hasElevatedLoss {
            return TsubasaXPalette.warning(for: colorScheme)
        }
        return .secondary
    }

    private var memorySummary: String {
        guard isActive, memoryStats.processFootprint > 0 else { return "内存 —" }
        let used = ByteRateFormatter.formatBytes(memoryStats.processFootprint)
        return "内存 \(used) / \(TsubasaXConstants.extensionMemoryHardLimitMiB) MiB"
    }

    private var memoryColor: Color {
        guard isActive else { return .secondary }
        if memoryStats.processFootprint >= UInt64(TsubasaXConstants.extensionMemoryCriticalBytes) {
            return TsubasaXPalette.danger(for: colorScheme)
        }
        if memoryStats.processFootprint >= UInt64(TsubasaXConstants.extensionMemoryWarningBytes) {
            return TsubasaXPalette.warning(for: colorScheme)
        }
        return .secondary
    }
}

// Stopped-state single-row default outbound selector card.
public struct TsubasaXDefaultOutboundRowCard: View {
    private let outboundLabel: String
    private let activeNodeCount: Int
    private let onTap: @MainActor () -> Void

    public init(
        outboundLabel: String,
        activeNodeCount: Int,
        onTap: @escaping @MainActor () -> Void
    ) {
        self.outboundLabel = outboundLabel
        self.activeNodeCount = activeNodeCount
        self.onTap = onTap
    }

    public var body: some View {
        Button(action: onTap) {
            TsubasaXSurfaceCard {
                HStack(spacing: TsubasaXSpacing.sm) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text("默认出口")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                        Text(outboundLabel)
                            .font(.headline.weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                    }
                    Spacer(minLength: TsubasaXSpacing.sm)
                    Text("\(activeNodeCount) 个节点")
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(.tertiary)
                }
                .contentShape(Rectangle())
            }
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
    }
}

// Egern / Surge style Policy Group Card and 2-column Node Grid Tile.
public struct TsubasaXPolicyGroupCard: View {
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
        TsubasaXSurfaceCard(padding: 15) {
            HStack(spacing: TsubasaXSpacing.md) {
                VStack(alignment: .leading, spacing: 4) {
                    HStack(spacing: 6) {
                        Text(title)
                            .font(.headline)
                            .foregroundStyle(.primary)
                        if isCustom {
                            TsubasaXCapabilityBadge("自定义", tint: TsubasaXPalette.brand(for: colorScheme))
                        }
                    }
                    Text(chainText)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: TsubasaXSpacing.sm)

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

public struct TsubasaXNodeGridTile: View {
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
        let brand = TsubasaXPalette.brand(for: colorScheme)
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
                : TsubasaXPalette.cardSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
                .strokeBorder(
                    isSelected
                        ? brand
                        : (colorScheme == .dark ? Color.white.opacity(0.08) : Color.black.opacity(0.05)),
                    lineWidth: isSelected ? 1.5 : 0.6
                )
        )
        .accessibilityElement(children: .combine)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}
