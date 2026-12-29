import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct MacTsubasaTelemetryDetailsCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let telemetry: TsubasaOutboundTelemetry
    @State private var isTransportDetailsExpanded = false
    @State private var isScorecardExpanded = false

    var body: some View {
        let details = TsubasaLinkDetails(telemetry: telemetry)
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                scoreHeader(details)
                coreMetricsGrid(details)
                transportDisclosureSection(details)
            }
        }
    }

    private func scoreHeader(_ details: TsubasaLinkDetails) -> some View {
        let updatedText = TsubasaTelemetryFormatter.scorecardUpdatedTime(details.scorecardUpdatedAt)
        return HStack(alignment: .center, spacing: 14) {
            if let rawScore = details.scorePoints {
                let score = min(max(rawScore, 0), 100)
                let tier = MacLinkScoreTier(score: score)
                TsubasaXScoreRing(score: score, tint: tier.tint(for: scheme), size: 54)
            } else {
                TsubasaXIconBadge(
                    "antenna.radiowaves.left.and.right",
                    tint: fallbackTint(details.fallbackState),
                    size: 44,
                    style: .soft
                )
            }

            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 8) {
                    Text("Tsubasa 链路遥测")
                        .font(.system(size: 13.5, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                    headerStatusPill(details)
                }
                HStack(spacing: 6) {
                    Text(details.fallbackState.title)
                        .foregroundStyle(
                            details.fallbackState == .anyTLSFallback
                                ? MacPalette.warning(scheme)
                                : MacPalette.secondaryText(scheme)
                        )
                    if !updatedText.isEmpty {
                        Text(verbatim: "· 更新于 \(updatedText)")
                            .foregroundStyle(MacPalette.tertiaryText(scheme))
                    }
                }
                .font(.system(size: 11.5).monospacedDigit())
                .lineLimit(1)
            }

            Spacer(minLength: 8)

            HStack(spacing: 6) {
                headerCounterChip(label: "开放流", value: String(details.openStreams))
                headerCounterChip(label: "活跃连接", value: String(telemetry.activeConnections))
            }
        }
    }

    @ViewBuilder
    private func headerStatusPill(_ details: TsubasaLinkDetails) -> some View {
        if let rawScore = details.scorePoints {
            let tier = MacLinkScoreTier(score: min(max(rawScore, 0), 100))
            TsubasaXStatusPill(tier.title, symbol: tier.symbol, tint: tier.tint(for: scheme))
        } else {
            let symbol = details.fallbackState == .anyTLSFallback
                ? "exclamationmark.triangle.fill"
                : "checkmark.shield.fill"
            TsubasaXStatusPill(details.fallbackState.title, symbol: symbol, tint: fallbackTint(details.fallbackState))
        }
    }

    private func headerCounterChip(label: String, value: String) -> some View {
        HStack(spacing: 4) {
            Text(label).foregroundStyle(MacPalette.tertiaryText(scheme))
            Text(verbatim: value).fontWeight(.semibold).foregroundStyle(MacPalette.primaryText(scheme))
        }
        .font(.system(size: 11).monospacedDigit())
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(MacPalette.insetFill(scheme), in: Capsule())
        .overlay(Capsule().strokeBorder(MacPalette.separator(scheme), lineWidth: 0.5))
    }

    private func coreMetricsGrid(_ details: TsubasaLinkDetails) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                bandwidthTile(details)
                lossTile(details)
                pathsAndStreamsTile(details)
                transportChannelTile(details)
            }
        }
    }

    private func bandwidthTile(_ details: TsubasaLinkDetails) -> some View {
        let subtitle = if details.fecEnabled, let rate = details.fecRecoveryRate {
            "FEC 恢复 \(TsubasaTelemetryFormatter.percent(rate))"
        } else if details.harqEnabled {
            "HARQ 就绪"
        } else {
            details.fallbackState.title
        }
        return TsubasaXMetricTile(
            title: "预估带宽",
            value: TsubasaTelemetryFormatter.bandwidth(details.bandwidthMbps),
            symbol: "speedometer",
            tint: MacPalette.downloadChart(scheme),
            subtitle: subtitle
        )
    }

    private func lossTile(_ details: TsubasaLinkDetails) -> some View {
        let loss = telemetry.lossRate
        let valueTint: Color = loss >= 0.10 ? MacPalette
            .danger(scheme) : (loss >= 0.03 ? MacPalette.warning(scheme) : .primary)
        let subtitle = details.fecEnabled && details.fecRecovered > 0
            ? "已恢复 \(String(details.fecRecovered)) 包"
            : (loss >= 0.03 ? "建议关注链路" : "传输稳定")
        return TsubasaXMetricTile(
            title: "实时丢包",
            value: TsubasaTelemetryFormatter.percent(loss),
            symbol: "waveform.path.ecg",
            tint: loss >= 0.03 ? valueTint : MacPalette.connected(scheme),
            valueTint: valueTint,
            subtitle: subtitle
        )
    }

    private func pathsAndStreamsTile(_ details: TsubasaLinkDetails) -> some View {
        let hasPaths = !details.paths.isEmpty
        let value = hasPaths
            ? "\(String(details.activePathCount)) / \(String(details.paths.count)) 路径"
            : "\(String(details.openStreams)) 流"
        let subtitle = hasPaths
            ? "活跃流 \(String(details.openStreams))"
            : (details.hasRelayChain ? "\(String(details.hops.count)) 跳中继" : "单路径传输")
        return TsubasaXMetricTile(
            title: hasPaths ? "活跃路径" : "活跃流",
            value: value,
            symbol: "point.3.connected.trianglepath.dotted",
            tint: MacPalette.brand(scheme),
            subtitle: subtitle
        )
    }

    private func transportChannelTile(_ details: TsubasaLinkDetails) -> some View {
        let isFallback = details.fallbackState == .anyTLSFallback
        let tint = fallbackTint(details.fallbackState)
        let subtitle = details.fallbackCount > 0
            ? "累计回退 \(String(details.fallbackCount)) 次"
            : (details.http3DowngradeCount > 0 ? "HTTP/3 降级 \(String(details.http3DowngradeCount)) 次" : "原生协议运行")
        return TsubasaXMetricTile(
            title: "传输通道",
            value: details.fallbackState.title,
            symbol: isFallback ? "exclamationmark.triangle.fill" : "lock.shield.fill",
            tint: tint,
            valueTint: isFallback ? tint : .primary,
            subtitle: subtitle
        )
    }

    private func fallbackTint(_ state: TsubasaFallbackState) -> Color {
        switch state {
        case .native: return MacPalette.connected(scheme)
        case .anyTLSFallback: return MacPalette.warning(scheme)
        case .anyTLSOnly: return MacPalette.brand(scheme)
        }
    }
}

private extension MacTsubasaTelemetryDetailsCard {
    func transportDisclosureSection(_ details: TsubasaLinkDetails) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 10) {
            Button {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.16) : .snappy(duration: 0.22)) {
                    isTransportDetailsExpanded.toggle()
                }
            } label: {
                HStack(spacing: 8) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.system(size: 11.5, weight: .semibold))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                    Text("底层传输详情")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                    if !details.paths.isEmpty {
                        TsubasaXCapabilityBadge("\(String(details.paths.count)) 路径", tint: .secondary)
                    }
                    if details.hasRelayChain {
                        TsubasaXCapabilityBadge("\(String(details.hops.count)) 跳", tint: .secondary)
                    }
                    Spacer(minLength: 8)
                    Text(isTransportDetailsExpanded ? "收起" : "展开")
                        .font(.system(size: 11))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                        .rotationEffect(.degrees(isTransportDetailsExpanded ? 180 : 0))
                }
                .padding(.horizontal, 12)
                .frame(height: 36)
                .background(MacPalette.insetFill(scheme), in: shape)
                .overlay(shape.strokeBorder(MacPalette.separator(scheme).opacity(0.75), lineWidth: 0.5))
                .contentShape(shape)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isTransportDetailsExpanded ? "收起底层传输详情" : "展开底层传输详情")

            if isTransportDetailsExpanded {
                VStack(alignment: .leading, spacing: 12) {
                    lowLevelParameterGrid(details)
                    if !details.paths.isEmpty { pathsSection(details) }
                    if details.hasRelayChain { hopsSection(details.hops) }
                    if details.hasLookCutSites { lookCutSitesSection(details.lookCutSites) }
                    if !details.scorecard.isEmpty { scorecardDisclosure(details.scorecard) }
                }
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    func lowLevelParameterGrid(_ details: TsubasaLinkDetails) -> some View {
        let fecTitle = details.harqEnabled ? "FEC · HARQ" : (details.fecEnabled ? "FEC 纠错" : "FEC / HARQ")
        let fecValue = if !details.fecEnabled {
            details.harqEnabled ? "HARQ 就绪" : "未启用"
        } else if let rate = details.fecRecoveryRate {
            "恢复 \(TsubasaTelemetryFormatter.percent(rate))"
        } else {
            details.harqEnabled ? "HARQ 待样本" : "已启用"
        }
        let fallbackValue: String = switch details.fallbackState {
        case .anyTLSFallback:
            "回退中 · \(String(details.fallbackCount)) 次"
        case .anyTLSOnly:
            "纯 AnyTLS"
        case .native:
            details.fallbackCount > 0 ? "原生 · 曾回退 \(String(details.fallbackCount)) 次" : "原生 · 0 次"
        }

        return Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 10) {
            GridRow {
                compactInfoTile(
                    title: "丢包窗口 / MaxWire",
                    value: "\(TsubasaTelemetryFormatter.sizeWindow(details.sizeWindow)) · "
                        + TsubasaTelemetryFormatter.wireSize(details.maxWire)
                )
                compactInfoTile(
                    title: fecTitle,
                    value: fecValue,
                    footnote: details.fecEnabled && details.fecRecovered > 0
                        ? "已恢复 \(String(details.fecRecovered)) 包"
                        : nil
                )
                compactInfoTile(
                    title: "AnyTLS 回退",
                    value: fallbackValue,
                    valueTint: details.fallbackState == .anyTLSFallback
                        ? MacPalette.warning(scheme)
                        : MacPalette.primaryText(scheme)
                )
                compactInfoTile(
                    title: "HTTP/3 降级",
                    value: "\(String(details.http3DowngradeCount)) 次",
                    valueTint: details.http3DowngradeCount > 0
                        ? MacPalette.warning(scheme)
                        : MacPalette.primaryText(scheme)
                )
            }
        }
    }

    func compactInfoTile(
        title: String,
        value: String,
        footnote: String? = nil,
        valueTint: Color? = nil
    ) -> some View {
        insetTile(horizontal: 10, vertical: 8, expandHeight: true) {
            VStack(alignment: .leading, spacing: 3) {
                Text(title).font(.system(size: 10.5)).foregroundStyle(MacPalette.secondaryText(scheme)).lineLimit(1)
                Text(verbatim: value)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(valueTint ?? MacPalette.primaryText(scheme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Spacer(minLength: 0)
                if let footnote, !footnote.isEmpty {
                    Text(verbatim: footnote)
                        .font(.system(size: 10).monospacedDigit())
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                        .lineLimit(1)
                }
            }
        }
    }

    func pathsSection(_ details: TsubasaLinkDetails) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("多路径健康")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                Spacer()
                Text(verbatim: "活跃 \(String(details.activePathCount)) / \(String(details.paths.count))")
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
            }
            ForEach(details.paths, id: \.id) { pathHealthRow($0) }
        }
    }

    func pathHealthRow(_ path: TsubasaPathTelemetry) -> some View {
        let tint = pathTint(path.state)
        let metrics = "\(TsubasaTelemetryFormatter.rtt(path.rttMS))"
            + " · ↑\(TsubasaTelemetryFormatter.percent(path.knownOutboundLoss))"
            + " ↓\(TsubasaTelemetryFormatter.percent(path.knownInboundLoss))"
            + " · ↑\(String(path.sent)) / ↓\(String(path.received))"
        return insetTile(horizontal: 11, vertical: 9) {
            VStack(alignment: .leading, spacing: 7) {
                HStack(spacing: 8) {
                    Text(verbatim: "P\(String(path.id))")
                        .font(.system(size: 10.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .padding(.horizontal, 6.5)
                        .padding(.vertical, 2)
                        .background(MacPalette.subtleFill(scheme), in: Capsule())
                    TsubasaXStatusPill(
                        TsubasaTelemetryFormatter.pathStateTitle(path.state),
                        symbol: TsubasaTelemetryFormatter.pathStateSymbol(path.state),
                        tint: tint
                    )
                    if path.pressed == true {
                        TsubasaXCapabilityBadge("拥塞受限", tint: MacPalette.warning(scheme))
                    }
                    Spacer(minLength: 8)
                    Text(verbatim: metrics)
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .lineLimit(1)
                }
                GeometryReader { proxy in
                    ZStack(alignment: .leading) {
                        Capsule().fill(MacPalette.subtleFill(scheme))
                        Capsule().fill(tint).frame(width: max(4, proxy.size.width * pathHealthRatio(path)))
                    }
                }
                .frame(height: 4.5)
                .accessibilityHidden(true)
            }
        }
    }

    func hopsSection(_ hops: [TsubasaHopTelemetry]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(verbatim: "中继逐跳指标（\(String(hops.count)) 跳）")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            ForEach(hops, id: \.hop) { hop in
                let rtt = TsubasaTelemetryFormatter.rtt(hop.minRTTMS)
                let loss = TsubasaTelemetryFormatter.percent(hop.lossRate)
                let bw = TsubasaTelemetryFormatter.bandwidth(hop.btlBwMbps > 0 ? hop.btlBwMbps : nil)
                let win = hop.sizeWindow.map { " · 窗 \(TsubasaTelemetryFormatter.sizeWindow($0))" } ?? ""
                insetTile(horizontal: 10, vertical: 7) {
                    HStack(spacing: 8) {
                        TsubasaXCapabilityBadge(
                            hop.hop == 0 ? "首跳" : "第 \(String(hop.hop + 1)) 跳",
                            tint: MacPalette.brand(scheme)
                        )
                        Spacer(minLength: 8)
                        Text(verbatim: "\(rtt) · 丢包 \(loss) · \(bw)\(win)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .lineLimit(1)
                    }
                }
            }
        }
    }

    func lookCutSitesSection(_ sites: [String]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("已规避拦截站点")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                Spacer()
                TsubasaXCapabilityBadge(String(sites.count), tint: MacPalette.warning(scheme))
            }
            insetTile(horizontal: 10, vertical: 8) {
                Text(verbatim: sites.joined(separator: ", "))
                    .font(.system(size: 11, design: .monospaced))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .textSelection(.enabled)
            }
        }
    }

    func insetTile(
        horizontal: CGFloat,
        vertical: CGFloat,
        expandHeight: Bool = false,
        @ViewBuilder content: () -> some View
    ) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return content()
            .padding(.horizontal, horizontal)
            .padding(.vertical, vertical)
            .frame(maxWidth: .infinity, maxHeight: expandHeight ? .infinity : nil, alignment: .topLeading)
            .background(MacPalette.insetFill(scheme), in: shape)
            .overlay(shape.strokeBorder(MacPalette.separator(scheme).opacity(0.6), lineWidth: 0.5))
    }

    func scorecardDisclosure(_ scorecard: String) -> some View {
        DisclosureGroup("评分卡原文", isExpanded: $isScorecardExpanded) {
            Text(verbatim: scorecard)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        }
        .font(.system(size: 11))
        .foregroundStyle(MacPalette.secondaryText(scheme))
    }

    func pathTint(_ state: TsubasaPathState) -> Color {
        switch state {
        case .active: MacPalette.connected(scheme)
        case .standby: MacPalette.secondaryText(scheme)
        case .dead: MacPalette.danger(scheme)
        }
    }

    func pathHealthRatio(_ path: TsubasaPathTelemetry) -> Double {
        switch path.state {
        case .dead: 0.08
        case .standby: 0.35
        case .active:
            max(
                0.20,
                1.0 - min(0.65, max(path.knownOutboundLoss ?? 0, path.knownInboundLoss ?? 0) * 4.5)
                    - (path.pressed == true ? 0.15 : 0.0)
            )
        }
    }
}

private struct MacLinkScoreTier {
    let title: String
    let symbol: String
    let tint: (ColorScheme) -> Color

    init(score: Int) {
        if score >= 85 {
            title = "优秀"
            symbol = "checkmark.seal.fill"
            tint = MacPalette.connected
        } else if score >= 70 {
            title = "良好"
            symbol = "checkmark.circle.fill"
            tint = MacPalette.brand
        } else if score >= 50 {
            title = "波动"
            symbol = "exclamationmark.triangle.fill"
            tint = MacPalette.warning
        } else {
            title = "受限"
            symbol = "exclamationmark.octagon.fill"
            tint = MacPalette.danger
        }
    }

    func tint(for scheme: ColorScheme) -> Color {
        tint(scheme)
    }
}
