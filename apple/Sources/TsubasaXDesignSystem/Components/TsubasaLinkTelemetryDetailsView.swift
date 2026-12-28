import SwiftUI
import TsubasaXShared

// Renders expanded Tsubasa transport metrics (bandwidth, sizing window, FEC/HARQ, fallback,
// per-path status, and per-hop relay metrics) inside the route topology card.
public struct TsubasaXLinkTelemetryDetailsView: View {
    @Environment(\.colorScheme) private var colorScheme
    private let details: TsubasaLinkDetails
    @State private var isScorecardExpanded = false

    public init(telemetry: TsubasaOutboundTelemetry) {
        details = TsubasaLinkDetails(telemetry: telemetry)
    }

    public init(details: TsubasaLinkDetails) {
        self.details = details
    }

    private let gridColumns = [
        GridItem(.flexible(), spacing: TsubasaXSpacing.sm),
        GridItem(.flexible(), spacing: TsubasaXSpacing.sm),
    ]

    public var body: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
            Divider()
            summaryGrid
            if !details.paths.isEmpty {
                pathsSection
            }
            if details.hasRelayChain {
                hopsSection
            }
            if details.hasScorecardInfo {
                scorecardSection
            }
            if details.hasLookCutSites {
                lookCutSitesSection
            }
        }
    }

    private var summaryGrid: some View {
        LazyVGrid(columns: gridColumns, alignment: .leading, spacing: TsubasaXSpacing.sm) {
            metricTile(
                title: "上行带宽估算",
                value: TsubasaTelemetryFormatter.bandwidth(details.bandwidthMbps),
                footnote: details.openStreams > 0 ? "活跃流 \(details.openStreams)" : nil
            )
            metricTile(
                title: "丢包窗口 / MaxWire",
                value: "\(TsubasaTelemetryFormatter.sizeWindow(details.sizeWindow)) · "
                    + TsubasaTelemetryFormatter.wireSize(details.maxWire)
            )
            metricTile(
                title: fecTitle,
                value: fecValue,
                footnote: details.fecEnabled && details.fecRecovered > 0 ? "已恢复 \(details.fecRecovered) 包" : nil
            )
            metricTile(
                title: "AnyTLS 回退",
                value: fallbackValue,
                footnote: details.http3DowngradeCount > 0 ? "HTTP/3 降级 \(details.http3DowngradeCount) 次" : nil,
                valueTint: details.fallbackState == .anyTLSFallback
                    ? TsubasaXPalette.warning(for: colorScheme)
                    : .primary
            )
        }
    }

    private var fecTitle: String {
        if details.harqEnabled {
            return "FEC · HARQ"
        }
        return details.fecEnabled ? "FEC 纠错" : "FEC / HARQ"
    }

    private var fecValue: String {
        guard details.fecEnabled else { return "未启用" }
        if let rate = details.fecRecoveryRate {
            return "恢复 \(TsubasaTelemetryFormatter.percent(rate))"
        }
        return details.harqEnabled ? "HARQ 就绪" : "已启用"
    }

    private var fallbackValue: String {
        switch details.fallbackState {
        case .anyTLSFallback:
            return "回退中 · \(details.fallbackCount) 次"
        case .anyTLSOnly:
            return "纯 AnyTLS"
        case .native:
            return details.fallbackCount > 0 ? "原生 · 曾回退 \(details.fallbackCount) 次" : "原生 · 0 次"
        }
    }
}

private extension TsubasaXLinkTelemetryDetailsView {
    var pathsSection: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            HStack {
                Text("多路径状态")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("活跃 \(details.activePathCount)/\(details.paths.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }
            VStack(spacing: 6) {
                ForEach(details.paths, id: \.id) { path in
                    pathRow(path)
                }
            }
        }
    }

    func pathRow(_ path: TsubasaPathTelemetry) -> some View {
        let tint = pathTint(path.state)
        let stateTitle = TsubasaTelemetryFormatter.pathStateTitle(path.state)
        let rttText = TsubasaTelemetryFormatter.rtt(path.rttMS)
        let upLoss = TsubasaTelemetryFormatter.percent(path.knownOutboundLoss)
        let downLoss = TsubasaTelemetryFormatter.percent(path.knownInboundLoss)

        return HStack(spacing: TsubasaXSpacing.xs) {
            Image(systemName: TsubasaTelemetryFormatter.pathStateSymbol(path.state))
                .font(.caption2)
                .foregroundStyle(tint)
                .accessibilityHidden(true)
            Text("P\(path.id)")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
            Text(stateTitle)
                .font(.caption2.weight(.medium))
                .foregroundStyle(tint)
            if path.pressed == true {
                TsubasaXCapabilityBadge("饱和", tint: TsubasaXPalette.warning(for: colorScheme))
            }
            Spacer(minLength: 4)
            Text("\(rttText) · 上 \(upLoss) / 下 \(downLoss)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("路径 \(path.id)，\(stateTitle)，延迟 \(rttText)，上行丢包 \(upLoss)，下行丢包 \(downLoss)")
    }

    var hopsSection: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            Text("中继逐跳指标")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 6) {
                ForEach(details.hops, id: \.hop) { hop in
                    hopRow(hop)
                }
            }
        }
    }

    func hopRow(_ hop: TsubasaHopTelemetry) -> some View {
        let rttText = TsubasaTelemetryFormatter.rtt(hop.minRTTMS)
        let lossText = TsubasaTelemetryFormatter.percent(hop.lossRate)
        let bwText = TsubasaTelemetryFormatter.bandwidth(hop.btlBwMbps > 0 ? hop.btlBwMbps : nil)
        let windowSuffix = hop.sizeWindow.map { " · 窗 \(TsubasaTelemetryFormatter.sizeWindow($0))" } ?? ""

        return HStack(spacing: TsubasaXSpacing.xs) {
            Text("第 \(hop.hop + 1) 跳")
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(.primary)
            Spacer(minLength: 4)
            Text("\(rttText) · 丢包 \(lossText) · \(bwText)\(windowSuffix)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .accessibilityElement(children: .combine)
    }

    var scorecardSection: some View {
        let scoreText = TsubasaTelemetryFormatter.score(details.scorePoints)
        let updatedText = TsubasaTelemetryFormatter.scorecardUpdatedTime(details.scorecardUpdatedAt)
        return VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            HStack {
                Text("链路评分")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(scoreText)
                    .font(.caption.weight(.semibold).monospacedDigit())
                    .foregroundStyle(.primary)
                Spacer()
                if !updatedText.isEmpty {
                    Text(updatedText)
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }
            if !details.scorecard.isEmpty {
                DisclosureGroup("评分卡原文", isExpanded: $isScorecardExpanded) {
                    Text(details.scorecard)
                        .font(.caption2.monospaced())
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
                .font(.caption2)
            }
        }
    }

    var lookCutSitesSection: some View {
        let joinedSites = details.lookCutSites.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            HStack {
                Text("已规避拦截站点")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("\(details.lookCutSites.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(TsubasaXPalette.warning(for: colorScheme))
            }
            Text(joinedSites)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("已规避拦截站点，共 \(details.lookCutSites.count) 个，\(joinedSites)")
    }

    func metricTile(
        title: String,
        value: String,
        footnote: String? = nil,
        valueTint: Color = .primary
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(valueTint)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            if let footnote {
                Text(footnote)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            TsubasaXPalette.tileSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }

    func pathTint(_ state: TsubasaPathState) -> Color {
        switch state {
        case .active:
            return TsubasaXPalette.connected(for: colorScheme)
        case .standby:
            return .secondary
        case .dead:
            return TsubasaXPalette.danger(for: colorScheme)
        }
    }
}
