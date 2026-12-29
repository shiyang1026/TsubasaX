import SwiftUI
import TsubasaXShared

// Visual link quality & transport telemetry breakdown:
// - Prominent score ring + semantic health pill
// - Uniform equal-height 2x2 core KPI grid
// - Collapsible "底层传输详情" for low-frequency protocol metrics, multi-path health bars, hops, and raw scorecard
public struct TsubasaXLinkTelemetryDetailsView: View {
    @Environment(\.colorScheme) var colorScheme
    @Environment(\.accessibilityReduceMotion) var reduceMotion

    let details: TsubasaLinkDetails
    let lossRate: Double?
    let memoryStats: MemoryStatsSnapshot?
    let showMemoryLimit: Bool

    @State var isTransportDetailsExpanded = false
    @State var isScorecardExpanded = false

    public init(
        telemetry: TsubasaOutboundTelemetry,
        memoryStats: MemoryStatsSnapshot? = nil,
        showMemoryLimit: Bool = true
    ) {
        details = TsubasaLinkDetails(telemetry: telemetry)
        lossRate = telemetry.lossRate
        self.memoryStats = memoryStats
        self.showMemoryLimit = showMemoryLimit
    }

    public init(
        details: TsubasaLinkDetails,
        lossRate: Double? = nil,
        memoryStats: MemoryStatsSnapshot? = nil,
        showMemoryLimit: Bool = true
    ) {
        self.details = details
        self.lossRate = lossRate ?? details.paths.first(where: { $0.state == .active })?.knownOutboundLoss
        self.memoryStats = memoryStats
        self.showMemoryLimit = showMemoryLimit
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
            Divider()

            if details.scorePoints != nil {
                scoreRingHeader
            }

            coreMetricGrid

            transportDisclosureSection
        }
    }

    private var scoreRingHeader: some View {
        let score = min(max(details.scorePoints ?? 0, 0), 100)
        let tier = LinkScoreTier.classify(score)
        let tierColor = tier.tint(for: colorScheme)
        let updatedText = TsubasaTelemetryFormatter.scorecardUpdatedTime(details.scorecardUpdatedAt)

        return HStack(spacing: 14) {
            TsubasaXScoreRing(score: score, tint: tierColor)

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: TsubasaXSpacing.sm) {
                    Text("链路评分")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                    TsubasaXStatusPill(tier.title, symbol: tier.symbol, tint: tierColor)
                }

                HStack(spacing: 6) {
                    Text(details.fallbackState.title)
                        .foregroundStyle(
                            details.fallbackState == .anyTLSFallback
                                ? TsubasaXPalette.warning(for: colorScheme)
                                : .secondary
                        )
                    if !updatedText.isEmpty {
                        Text("· 更新于 \(updatedText)")
                            .foregroundStyle(.tertiary)
                    }
                }
                .font(.caption.monospacedDigit())
                .lineLimit(1)
                .minimumScaleFactor(0.85)
            }

            Spacer(minLength: 0)
        }
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("链路评分 \(score) 分，评级\(tier.title)，\(details.fallbackState.title)")
    }

    private var coreMetricGrid: some View {
        Grid(
            alignment: .topLeading,
            horizontalSpacing: TsubasaXSpacing.sm,
            verticalSpacing: TsubasaXSpacing.sm
        ) {
            GridRow {
                bandwidthTile
                lossTile
            }
            GridRow {
                pathsAndStreamsTile
                fourthCoreTile
            }
        }
    }

    private var bandwidthTile: some View {
        let bwText = TsubasaTelemetryFormatter.bandwidth(details.bandwidthMbps)
        let subtitle: String = if details.fecEnabled, let rate = details.fecRecoveryRate {
            "纠错恢复 \(TsubasaTelemetryFormatter.percent(rate))"
        } else {
            details.fallbackState.title
        }
        return TsubasaXMetricTile(
            title: "预估带宽",
            value: bwText,
            symbol: "speedometer",
            tint: TsubasaXPalette.downloadChart(for: colorScheme),
            subtitle: subtitle
        )
    }

    private var lossTile: some View {
        let resolvedLoss = lossRate
        let valueTint: Color = if let resolvedLoss {
            if resolvedLoss >= 0.10 {
                TsubasaXPalette.danger(for: colorScheme)
            } else if resolvedLoss >= 0.03 {
                TsubasaXPalette.warning(for: colorScheme)
            } else {
                .primary
            }
        } else {
            .primary
        }
        let iconTint: Color = if let resolvedLoss, resolvedLoss >= 0.03 {
            valueTint
        } else {
            TsubasaXPalette.connected(for: colorScheme)
        }
        let subtitle = if details.fecEnabled, details.fecRecovered > 0 {
            "已恢复 \(details.fecRecovered) 包"
        } else if let resolvedLoss, resolvedLoss >= 0.03 {
            "建议关注链路"
        } else {
            "传输稳定"
        }

        return TsubasaXMetricTile(
            title: "实时丢包",
            value: TsubasaTelemetryFormatter.percent(resolvedLoss),
            symbol: "waveform.path.ecg",
            tint: iconTint,
            valueTint: valueTint,
            subtitle: subtitle
        )
    }

    private var pathsAndStreamsTile: some View {
        let value = if !details.paths.isEmpty {
            "\(details.activePathCount) / \(details.paths.count) 路径"
        } else {
            "\(details.openStreams) 流"
        }
        let subtitle: String = if !details.paths.isEmpty {
            "活跃流 \(details.openStreams)"
        } else {
            details.hasRelayChain ? "\(details.hops.count) 跳中继" : "单路径传输"
        }

        return TsubasaXMetricTile(
            title: details.paths.isEmpty ? "活跃流" : "活跃路径",
            value: value,
            symbol: "point.3.connected.trianglepath.dotted",
            tint: TsubasaXPalette.brand(for: colorScheme),
            subtitle: subtitle
        )
    }

    @ViewBuilder
    private var fourthCoreTile: some View {
        if showMemoryLimit, let memoryStats, memoryStats.processFootprint > 0 {
            let usedBytes = memoryStats.processFootprint
            let limitBytes = UInt64(max(1, TsubasaXConstants.extensionMemoryHardLimitBytes))
            let ratio = min(1.0, Double(usedBytes) / Double(limitBytes))
            let memoryTint = memoryUsageTint(footprint: usedBytes)
            let usedMiB = Double(usedBytes) / (1024.0 * 1024.0)
            let valueText = String(format: "%.1f / %d MiB", usedMiB, TsubasaXConstants.extensionMemoryHardLimitMiB)

            TsubasaXMetricTile(
                title: "扩展内存",
                value: valueText,
                symbol: "memorychip",
                tint: memoryTint,
                valueTint: usedBytes >= UInt64(TsubasaXConstants.extensionMemoryWarningBytes) ? memoryTint : .primary,
                progress: ratio,
                progressTint: memoryTint
            )
        } else {
            let isFallback = details.fallbackState == .anyTLSFallback
            let tint = isFallback
                ? TsubasaXPalette.warning(for: colorScheme)
                : TsubasaXPalette.connected(for: colorScheme)
            TsubasaXMetricTile(
                title: "传输通道",
                value: details.fallbackState.title,
                symbol: isFallback ? "exclamationmark.triangle.fill" : "lock.shield.fill",
                tint: tint,
                valueTint: isFallback ? tint : .primary,
                subtitle: details.fallbackCount > 0 ? "累计回退 \(details.fallbackCount) 次" : "原生协议运行"
            )
        }
    }

    private func memoryUsageTint(footprint: UInt64) -> Color {
        if footprint >= UInt64(TsubasaXConstants.extensionMemoryCriticalBytes) {
            return TsubasaXPalette.danger(for: colorScheme)
        }
        if footprint >= UInt64(TsubasaXConstants.extensionMemoryWarningBytes) {
            return TsubasaXPalette.warning(for: colorScheme)
        }
        return TsubasaXPalette.brand(for: colorScheme)
    }
}
