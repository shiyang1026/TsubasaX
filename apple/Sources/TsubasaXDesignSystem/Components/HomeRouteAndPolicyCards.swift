import SwiftUI
import TsubasaXShared

// Visual link topology card: iconized node capsules, semantic connection strip,
// compact quality pills, speedtest trigger, and expandable structured telemetry details.
public struct TsubasaXRouteTopologyCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isDetailsExpanded: Bool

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
        initiallyExpanded: Bool = false,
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
        _isDetailsExpanded = State(initialValue: initiallyExpanded)
        self.onSpeedTest = onSpeedTest
    }

    public var body: some View {
        TsubasaXSurfaceCard {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                headerRow
                topologyStrip
                compactFooterRow
                if isActive, isDetailsExpanded, let telemetry {
                    TsubasaXLinkTelemetryDetailsView(
                        telemetry: telemetry,
                        memoryStats: memoryStats,
                        showMemoryLimit: showMemoryLimit
                    )
                    .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
                }
            }
        }
    }

    private var headerRow: some View {
        HStack(spacing: TsubasaXSpacing.sm) {
            Text("链路拓扑")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            Spacer()

            if isActive, telemetry != nil {
                Button {
                    withAnimation(reduceMotion ? .easeInOut(duration: 0.16) : .snappy(duration: 0.24)) {
                        isDetailsExpanded.toggle()
                    }
                } label: {
                    HStack(spacing: 4) {
                        Text(isDetailsExpanded ? "收起详情" : "质量详情")
                            .font(.caption.weight(.semibold))
                        Image(systemName: isDetailsExpanded ? "chevron.up" : "chevron.down")
                            .font(.caption2.weight(.bold))
                    }
                    .foregroundStyle(TsubasaXPalette.brand(for: colorScheme))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 5)
                    .background(
                        TsubasaXPalette.brand(for: colorScheme).opacity(colorScheme == .dark ? 0.18 : 0.10),
                        in: Capsule()
                    )
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .padding(.vertical, -10)
                .accessibilityLabel(isDetailsExpanded ? "收起链路质量详情" : "展开链路质量详情")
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

        return HStack(spacing: 6) {
            endpointNode(
                symbol: localDeviceSymbol,
                label: "本机",
                tint: isActive ? TsubasaXPalette.brand(for: colorScheme) : .secondary
            )

            connectorLine(color: localTint)

            centerNodeCapsule(tint: centerTint)

            connectorLine(color: remoteTint)

            endpointNode(
                symbol: "globe",
                label: "互联网",
                tint: isActive ? TsubasaXPalette.connected(for: colorScheme) : .secondary
            )
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(topologyAccessibilitySummary)
    }

    private func endpointNode(symbol: String, label: String, tint: Color) -> some View {
        VStack(spacing: 4) {
            TsubasaXIconBadge(symbol, tint: tint, size: 30, style: .soft, shape: .circle)
            Text(label)
                .font(.caption2.weight(.medium))
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
        }
    }

    private func connectorLine(color: Color) -> some View {
        Capsule()
            .fill(
                LinearGradient(
                    colors: [color.opacity(0.45), color],
                    startPoint: .leading,
                    endPoint: .trailing
                )
            )
            .frame(height: 2.5)
            .frame(minWidth: 10, maxWidth: .infinity)
            .padding(.bottom, 16)
    }

    private func centerNodeCapsule(tint: Color) -> some View {
        VStack(spacing: 4) {
            HStack(spacing: 5) {
                Image(systemName: centerSymbolName)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(tint)
                    .accessibilityHidden(true)

                Text(midHopChainLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(isActive ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)

                if let rtt = formattedRTT {
                    Text(rtt)
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(tint)
                        .contentTransition(.numericText())
                        .fixedSize(horizontal: true, vertical: false)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(
                tint.opacity(colorScheme == .dark ? 0.16 : 0.10),
                in: Capsule()
            )
            .overlay(
                Capsule()
                    .strokeBorder(tint.opacity(isActive ? 0.30 : 0.14), lineWidth: 0.75)
            )

            Text(outboundMode.shortTitle)
                .font(.caption2)
                .foregroundStyle(.tertiary)
                .fixedSize(horizontal: true, vertical: false)
        }
        .layoutPriority(1)
    }

    private var compactFooterRow: some View {
        HStack(spacing: TsubasaXSpacing.sm) {
            HStack(spacing: 5) {
                Image(systemName: footerStatusSymbol)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(lossColor)
                    .accessibilityHidden(true)
                Text(lossSummary)
                    .foregroundStyle(lossColor)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            Spacer(minLength: 4)

            if showMemoryLimit, !isDetailsExpanded {
                HStack(spacing: 4) {
                    Image(systemName: "memorychip")
                        .font(.caption2)
                        .accessibilityHidden(true)
                    Text(memorySummary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.8)
                }
                .foregroundStyle(memoryColor)
            }
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.secondary)
    }
}

extension TsubasaXRouteTopologyCard {
    private var localDeviceSymbol: String {
        #if os(iOS)
        "iphone"
        #else
        "laptopcomputer"
        #endif
    }

    private var centerSymbolName: String {
        guard isActive else { return "circle.dashed" }
        if linkHealth.isDegraded {
            return "exclamationmark.triangle.fill"
        }
        if outboundMode == .direct || resolvedNodeName == "直连" {
            return "arrow.right.circle.fill"
        }
        return "bolt.shield.fill"
    }

    private var footerStatusSymbol: String {
        guard isActive else { return "pause.circle" }
        if linkHealth.hasElevatedLoss {
            return "exclamationmark.triangle.fill"
        }
        return "waveform.path.ecg"
    }

    private var topologyAccessibilitySummary: String {
        let base = "本机经由 \(midHopChainLabel) 连接互联网"
        if let rtt = formattedRTT {
            return "\(base)，延迟 \(rtt)"
        }
        return base
    }

    private var centerNodeTint: Color {
        guard isActive else { return .secondary.opacity(0.45) }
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
        var parts: [String] = []
        if telemetry.scoreAvailable {
            parts.append("评分 \(telemetry.scorePoints)")
        }
        let loss = String(format: "%.1f%%", telemetry.lossRate * 100)
        parts.append("丢包 \(loss)")
        if telemetry.btlBwMbps > 0 {
            parts.append(TsubasaTelemetryFormatter.bandwidth(telemetry.btlBwMbps))
        } else if telemetry.fallbackActive {
            parts.append("AnyTLS 回退")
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
        let usedMiB = Double(memoryStats.processFootprint) / (1024.0 * 1024.0)
        return String(format: "%.1f / %d MiB", usedMiB, TsubasaXConstants.extensionMemoryHardLimitMiB)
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
    @Environment(\.colorScheme) private var colorScheme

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
                HStack(spacing: TsubasaXSpacing.md) {
                    TsubasaXIconBadge(
                        "point.3.connected.trianglepath.dotted",
                        tint: TsubasaXPalette.brand(for: colorScheme),
                        size: 34,
                        style: .soft
                    )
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
