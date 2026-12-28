import SwiftUI
import TsubasaXShared

struct MacTsubasaTelemetryDetailsCard: View {
    @Environment(\.colorScheme) private var scheme
    let telemetry: TsubasaOutboundTelemetry
    @State private var isScorecardExpanded = false

    var body: some View {
        let details = TsubasaLinkDetails(telemetry: telemetry)
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 14) {
                headerRow(details)
                metricsGrid(details)
                if details.hasScorecardInfo {
                    scorecardSection(details)
                }
                if details.hasLookCutSites {
                    lookCutSitesSection(details.lookCutSites)
                }
                if !details.paths.isEmpty {
                    pathsSection(details.paths)
                }
                if details.hasRelayChain {
                    hopsSection(details.hops)
                }
            }
        }
    }

    private func headerRow(_ details: TsubasaLinkDetails) -> some View {
        HStack(spacing: 8) {
            Text("Tsubasa 协议链路遥测")
                .font(.system(size: 12.5, weight: .semibold))
                .foregroundStyle(MacPalette.primaryText(scheme))
            fallbackBadge(details)
            Spacer()
            Text("开放流 \(details.openStreams) · 活跃连接 \(telemetry.activeConnections)")
                .font(.system(size: 11).monospacedDigit())
                .foregroundStyle(MacPalette.tertiaryText(scheme))
        }
    }

    private func fallbackBadge(_ details: TsubasaLinkDetails) -> some View {
        let tint: Color = switch details.fallbackState {
        case .native: MacPalette.connected(scheme)
        case .anyTLSFallback: MacPalette.warning(scheme)
        case .anyTLSOnly: MacPalette.brand(scheme)
        }
        let suffix = details.fallbackCount > 0 ? "（回退 \(details.fallbackCount) 次）" : ""
        return MacCapabilityTag(text: "\(details.fallbackState.title)\(suffix)", tint: tint)
    }

    private func metricsGrid(_ details: TsubasaLinkDetails) -> some View {
        let columns = Array(repeating: GridItem(.flexible(), spacing: 12), count: 4)
        return LazyVGrid(columns: columns, alignment: .leading, spacing: 10) {
            metricCell("上行带宽估算", TsubasaTelemetryFormatter.bandwidth(details.bandwidthMbps))
            metricCell(
                "丢包窗口 / MaxWire",
                "\(TsubasaTelemetryFormatter.sizeWindow(details.sizeWindow)) · "
                    + TsubasaTelemetryFormatter.wireSize(details.maxWire)
            )
            metricCell("FEC / HARQ 恢复", fecSummary(details))
            metricCell(
                "HTTP/3 主动降级",
                details.http3DowngradeCount > 0 ? "\(details.http3DowngradeCount) 次" : "0 次"
            )
        }
    }

    private func metricCell(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            Text(value)
                .font(.system(size: 12.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func fecSummary(_ details: TsubasaLinkDetails) -> String {
        guard details.fecEnabled else {
            return details.harqEnabled ? "HARQ 已启用" : "未启用"
        }
        let modeTag = details.harqEnabled ? "FEC+HARQ" : "FEC"
        if let rate = details.fecRecoveryRate {
            return "\(modeTag) \(TsubasaTelemetryFormatter.percent(rate))（\(details.fecRecovered) 包）"
        }
        return "\(modeTag) 待样本"
    }
}

private extension MacTsubasaTelemetryDetailsCard {
    func scorecardSection(_ details: TsubasaLinkDetails) -> some View {
        let scoreText = TsubasaTelemetryFormatter.score(details.scorePoints)
        let updatedText = TsubasaTelemetryFormatter.scorecardUpdatedTime(details.scorecardUpdatedAt)
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("链路评分")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                Text(scoreText)
                    .font(.system(size: 12, weight: .semibold).monospacedDigit())
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Spacer()
                if !updatedText.isEmpty {
                    Text("更新于 \(updatedText)")
                        .font(.system(size: 10.5).monospacedDigit())
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }
            }
            if !details.scorecard.isEmpty {
                DisclosureGroup("评分卡原文", isExpanded: $isScorecardExpanded) {
                    Text(details.scorecard)
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.top, 4)
                }
                .font(.system(size: 11))
            }
        }
    }

    func lookCutSitesSection(_ sites: [String]) -> some View {
        let joinedSites = sites.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text("已规避拦截站点")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                Spacer()
                Text("\(sites.count)")
                    .font(.system(size: 10.5, weight: .medium).monospacedDigit())
                    .foregroundStyle(MacPalette.warning(scheme))
            }
            Text(joinedSites)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    func pathsSection(_ paths: [TsubasaPathTelemetry]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("多路径状态（\(paths.count) 路）")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            VStack(spacing: 0) {
                pathTableHeader
                Rectangle().fill(MacPalette.separator(scheme)).frame(height: 0.5)
                ForEach(Array(paths.enumerated()), id: \.element.id) { index, path in
                    pathRow(path, isStriped: !index.isMultiple(of: 2))
                }
            }
            .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }

    var pathTableHeader: some View {
        HStack(spacing: 10) {
            Text("路径").frame(width: 56, alignment: .leading)
            Text("状态").frame(width: 72, alignment: .leading)
            Text("RTT").frame(width: 66, alignment: .trailing)
            Text("上行丢包").frame(width: 72, alignment: .trailing)
            Text("下行丢包").frame(width: 72, alignment: .trailing)
            Spacer()
            Text("收发包数").frame(width: 110, alignment: .trailing)
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(MacPalette.tertiaryText(scheme))
        .padding(.horizontal, 10)
        .frame(height: 24)
    }

    func pathRow(_ path: TsubasaPathTelemetry, isStriped: Bool) -> some View {
        let stateColor: Color = switch path.state {
        case .active: MacPalette.connected(scheme)
        case .standby: MacPalette.secondaryText(scheme)
        case .dead: MacPalette.danger(scheme)
        }
        return HStack(spacing: 10) {
            Text("#\(path.id)")
                .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .frame(width: 56, alignment: .leading)

            HStack(spacing: 4) {
                Image(systemName: TsubasaTelemetryFormatter.pathStateSymbol(path.state))
                    .font(.system(size: 8.5))
                Text(TsubasaTelemetryFormatter.pathStateTitle(path.state))
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(stateColor)
            .frame(width: 72, alignment: .leading)

            Text(TsubasaTelemetryFormatter.rtt(path.rttMS))
                .frame(width: 66, alignment: .trailing)
            Text(TsubasaTelemetryFormatter.percent(path.knownOutboundLoss))
                .frame(width: 72, alignment: .trailing)
            Text(TsubasaTelemetryFormatter.percent(path.knownInboundLoss))
                .frame(width: 72, alignment: .trailing)

            Spacer()

            if path.pressed == true {
                Text("拥塞受限")
                    .font(.system(size: 10, weight: .medium))
                    .foregroundStyle(MacPalette.warning(scheme))
            }
            Text("↑\(path.sent) / ↓\(path.received)")
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .frame(width: 110, alignment: .trailing)
        }
        .font(.system(size: 11).monospacedDigit())
        .foregroundStyle(MacPalette.primaryText(scheme))
        .padding(.horizontal, 10)
        .frame(height: 28)
        .background(isStriped ? MacPalette.zebraStripe(scheme) : .clear)
    }

    func hopsSection(_ hops: [TsubasaHopTelemetry]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("中继链逐跳指标（\(hops.count) 跳）")
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("跳序").frame(width: 56, alignment: .leading)
                    Text("最小 RTT").frame(width: 72, alignment: .trailing)
                    Text("丢包率").frame(width: 68, alignment: .trailing)
                    Text("瓶颈带宽").frame(width: 84, alignment: .trailing)
                    Spacer()
                    Text("丢包窗口").frame(width: 110, alignment: .trailing)
                }
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .padding(.horizontal, 10)
                .frame(height: 24)
                Rectangle().fill(MacPalette.separator(scheme)).frame(height: 0.5)
                ForEach(Array(hops.enumerated()), id: \.element.hop) { index, hop in
                    HStack(spacing: 10) {
                        Text(hop.hop == 0 ? "首跳" : "Hop \(hop.hop)")
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .frame(width: 56, alignment: .leading)
                        Text(TsubasaTelemetryFormatter.rtt(hop.minRTTMS))
                            .frame(width: 72, alignment: .trailing)
                        Text(TsubasaTelemetryFormatter.percent(hop.lossRate))
                            .frame(width: 68, alignment: .trailing)
                        Text(TsubasaTelemetryFormatter.bandwidth(hop.btlBwMbps > 0 ? hop.btlBwMbps : nil))
                            .frame(width: 84, alignment: .trailing)
                        Spacer()
                        Text(TsubasaTelemetryFormatter.sizeWindow(hop.sizeWindow))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .frame(width: 110, alignment: .trailing)
                    }
                    .font(.system(size: 11).monospacedDigit())
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .padding(.horizontal, 10)
                    .frame(height: 28)
                    .background(!index.isMultiple(of: 2) ? MacPalette.zebraStripe(scheme) : .clear)
                }
            }
            .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
    }
}
