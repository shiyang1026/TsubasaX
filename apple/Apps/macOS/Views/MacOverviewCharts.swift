import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacRouteTopologyCard: View {
    @Environment(\.colorScheme) private var scheme
    let isActive: Bool
    let canSpeedTest: Bool
    let outboundMode: OutboundMode
    let outboundLabel: String
    let resolvedNodeName: String
    let telemetry: TsubasaOutboundTelemetry?
    let linkHealth: LinkHealthStatus
    let isTesting: Bool
    @Binding var showTelemetryDetails: Bool
    let onSpeedTest: @MainActor () -> Void

    var body: some View {
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    Text("链路拓扑")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                    Spacer()
                    if isActive, telemetry != nil {
                        detailsToggleButton
                    }
                    speedTestButton
                }

                VStack(spacing: 8) {
                    topologyLine
                        .padding(.top, 4)
                    HStack {
                        Text("本机")
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                        Spacer(minLength: 6)
                        HStack(spacing: 4) {
                            Text(midChainLabel)
                                .fontWeight(.medium)
                                .foregroundStyle(
                                    isActive ? MacPalette.primaryText(scheme) : MacPalette.secondaryText(scheme)
                                )
                            if let rtt = formattedRTT {
                                Text("· \(rtt)")
                                    .fontWeight(.semibold)
                                    .foregroundStyle(centerTint)
                            }
                        }
                        .lineLimit(1)
                        Spacer(minLength: 6)
                        Text("互联网")
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                    }
                    .font(.system(size: 11.5).monospacedDigit())
                }

                Spacer(minLength: 2)

                if isActive, let telemetry {
                    telemetryHighlightsRow(TsubasaLinkDetails(telemetry: telemetry))
                }

                HStack {
                    Text(leftSummary)
                        .foregroundStyle(
                            linkHealth.hasElevatedLoss ? MacPalette.warning(scheme) : MacPalette.secondaryText(scheme)
                        )
                        .lineLimit(1)
                    Spacer(minLength: 8)
                    Text(rightSummary)
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                        .lineLimit(1)
                }
                .font(.system(size: 11.5).monospacedDigit())
            }
        }
    }

    private var detailsToggleButton: some View {
        Button {
            withAnimation(.easeInOut(duration: 0.18)) {
                showTelemetryDetails.toggle()
            }
        } label: {
            HStack(spacing: 3) {
                Text(showTelemetryDetails ? "收起详情" : "链路详情")
                    .font(.system(size: 11.5, weight: .medium))
                Image(systemName: showTelemetryDetails ? "chevron.up" : "chevron.down")
                    .font(.system(size: 9, weight: .semibold))
            }
            .foregroundStyle(MacPalette.secondaryText(scheme))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help("展开或收起多路径、逐跳、带宽与 FEC/HARQ 遥测")
    }

    private func telemetryHighlightsRow(_ details: TsubasaLinkDetails) -> some View {
        HStack(spacing: 6) {
            if let bw = details.bandwidthMbps {
                miniChip(TsubasaTelemetryFormatter.bandwidth(bw), tint: MacPalette.secondaryText(scheme))
            }
            if !details.paths.isEmpty {
                miniChip("\(details.activePathCount)/\(details.paths.count) 路", tint: MacPalette.secondaryText(scheme))
            }
            if !details.hops.isEmpty {
                miniChip("\(details.hops.count) 跳中继", tint: MacPalette.secondaryText(scheme))
            }
            if details.fecEnabled || details.harqEnabled {
                let tag = details.harqEnabled ? "HARQ" : "FEC"
                let text = details.fecRecoveryRate.map { "\(tag) \(TsubasaTelemetryFormatter.percent($0))" } ?? tag
                miniChip(text, tint: MacPalette.connected(scheme))
            }
            if details.fallbackState == .anyTLSFallback || details.fallbackCount > 0 {
                let text = details.fallbackCount > 0
                    ? "AnyTLS 回退 \(details.fallbackCount)"
                    : "AnyTLS 回退"
                miniChip(text, tint: MacPalette.warning(scheme))
            }
            if details.hasLookCutSites {
                miniChip("已规避 \(details.lookCutSites.count) 站", tint: MacPalette.warning(scheme))
            }
            Spacer(minLength: 0)
        }
    }

    private func miniChip(_ text: String, tint: Color) -> some View {
        Text(text)
            .font(.system(size: 10.5, weight: .medium).monospacedDigit())
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(MacPalette.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 5, style: .continuous))
            .lineLimit(1)
    }

    private var speedTestButton: some View {
        Button(action: onSpeedTest) {
            HStack(spacing: 4) {
                if isTesting {
                    ProgressView()
                        .controlSize(.mini)
                } else {
                    Image(systemName: "speedometer")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                Text(isActive ? "测速" : "离线测速")
                    .font(.system(size: 11.5, weight: .medium))
            }
            .foregroundStyle(canSpeedTest ? MacPalette.brand(scheme) : MacPalette.tertiaryText(scheme))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(!canSpeedTest || isTesting)
        .help(isActive ? "全部节点测速 (⌘⇧T)" : "离线延迟测速 (⌘⇧T)")
    }

    private var topologyLine: some View {
        let idle = MacPalette.separator(scheme)
        let leftLine: Color = if !isActive {
            idle
        } else if linkHealth.isDegraded {
            MacPalette.warning(scheme)
        } else {
            MacPalette.downloadChart(scheme)
        }
        let rightLine: Color = isActive ? MacPalette.brand(scheme) : idle
        let surface = MacPalette.cardSurface(scheme)

        return HStack(spacing: 0) {
            Circle()
                .fill(isActive ? MacPalette.primaryText(scheme) : MacPalette.tertiaryText(scheme))
                .frame(width: 8, height: 8)
            Rectangle()
                .fill(leftLine)
                .frame(height: 2)
            ZStack {
                if isActive {
                    Circle()
                        .fill(centerTint.opacity(0.22))
                        .frame(width: 18, height: 18)
                }
                Circle()
                    .strokeBorder(centerTint, lineWidth: 2)
                    .background(Circle().fill(surface))
                    .frame(width: 10, height: 10)
            }
            .frame(width: 18, height: 18)
            Rectangle()
                .fill(rightLine)
                .frame(height: 2)
            Circle()
                .strokeBorder(isActive ? MacPalette.brand(scheme) : MacPalette.tertiaryText(scheme), lineWidth: 2)
                .background(Circle().fill(surface))
                .frame(width: 8, height: 8)
        }
    }

    private var centerTint: Color {
        guard isActive else { return MacPalette.tertiaryText(scheme) }
        if linkHealth.isDegraded {
            return MacPalette.warning(scheme)
        }
        if let rtt = telemetry?.rttMS, rtt > 0 {
            return MacPalette.latency(Int(rtt.rounded()), scheme)
        }
        return MacPalette.connected(scheme)
    }

    private var formattedRTT: String? {
        guard isActive, let rtt = telemetry?.rttMS, rtt > 0 else { return nil }
        return String(format: "%.0f ms", rtt)
    }

    private var midChainLabel: String {
        let resolved = resolvedNodeName.isEmpty ? outboundLabel : resolvedNodeName
        if !outboundLabel.isEmpty, resolved != outboundLabel {
            return "\(outboundLabel) › \(MacOutboundNaming.display(resolved))"
        }
        return MacOutboundNaming.display(resolved)
    }

    private var leftSummary: String {
        guard isActive else { return "未连接" }
        guard let telemetry else {
            return outboundMode == .direct ? "直连模式" : "链路已就绪"
        }
        let transport = telemetry.activeTransport.lowercased()
        let proto = switch transport {
        case "anytls": "AnyTLS"
        case "tcp", "tcp_tls": "TCP"
        case "faketcp": "FakeTCP"
        default: "UDP · BBR"
        }
        let loss = String(format: "%.1f%%", telemetry.lossRate * 100)
        let encryption = telemetry.secured ? "已加密" : "握手中"
        return "\(proto) · 丢包 \(loss) · \(encryption)"
    }

    private var rightSummary: String {
        guard isActive else { return "等待启动" }
        if linkHealth.isDegraded {
            return "链路波动"
        }
        if outboundMode == .direct {
            return "全局直连"
        }
        if let telemetry {
            if telemetry.quiesced {
                return "链路空闲"
            }
            if telemetry.fallbackActive {
                return "回退通道运行"
            }
            if telemetry.scoreAvailable {
                return "链路评分 \(telemetry.scorePoints)"
            }
            return "隧道运行中"
        }
        return outboundMode == .global ? "全局代理" : "规则分流"
    }
}

struct MacActivityPulseCard: View {
    @Environment(\.colorScheme) private var scheme
    let samples: [TrafficSample]
    let downloadTotal: UInt64
    let uploadTotal: UInt64
    let activeConnections: Int
    let isActive: Bool
    let onOpenConnections: @MainActor () -> Void

    var body: some View {
        let latest = samples.last
        let peakDown = samples.reduce(0.0) { max($0, $1.downloadBytesPerSec) }
        let peakUp = samples.reduce(0.0) { max($0, $1.uploadBytesPerSec) }

        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("实时活动")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                    Spacer()
                    HStack(spacing: 18) {
                        rateInline(
                            label: "下载",
                            arrow: "arrow.down",
                            rate: latest?.downloadBytesPerSec ?? 0,
                            color: MacPalette.downloadChart(scheme)
                        )
                        rateInline(
                            label: "上传",
                            arrow: "arrow.up",
                            rate: latest?.uploadBytesPerSec ?? 0,
                            color: MacPalette.uploadChart(scheme)
                        )
                    }
                }

                MacOscilloscopeGraph(samples: samples)
                    .frame(height: 98)

                HStack {
                    Text("-60s")
                    Spacer()
                    Text(peakCaption(down: peakDown, up: peakUp))
                    Spacer()
                    Text("现在")
                }
                .font(.system(size: 10.5).monospacedDigit())
                .foregroundStyle(MacPalette.tertiaryText(scheme))

                HStack(spacing: 28) {
                    metricItem("本次总下载", DesktopByteFormat.bytes(downloadTotal))
                    metricItem("本次总上传", DesktopByteFormat.bytes(uploadTotal))
                    metricItem("活跃连接", "\(activeConnections)")
                    Spacer()
                    MacLinkButton(title: "查看全部连接", action: onOpenConnections)
                }
                .padding(.top, 4)
            }
        }
    }

    private func peakCaption(down: Double, up: Double) -> String {
        guard down > 0 || up > 0 else {
            return isActive ? "实时吞吐监测中" : "启动后显示近 60 秒双向脉动"
        }
        let downText = DesktopByteFormat.rate(down)
        let upText = DesktopByteFormat.rate(up)
        return "峰值 ↓\(downText)  ↑\(upText)"
    }

    private func rateInline(label: String, arrow: String, rate: Double, color: Color) -> some View {
        let parts = splitRate(rate)
        return HStack(alignment: .firstTextBaseline, spacing: 5) {
            HStack(spacing: 2) {
                Image(systemName: arrow)
                    .font(.system(size: 9.5, weight: .bold))
                Text(label)
                    .font(.system(size: 11, weight: .medium))
            }
            .foregroundStyle(color)
            Text(parts.number)
                .font(.system(size: 20, weight: .bold).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
                .contentTransition(.numericText())
            Text(parts.unit)
                .font(.system(size: 10.5, weight: .bold))
                .foregroundStyle(MacPalette.secondaryText(scheme))
        }
    }

    private func metricItem(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            Text(value)
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
                .contentTransition(.numericText())
        }
    }

    private func splitRate(_ bytesPerSec: Double) -> (number: String, unit: String) {
        let formatted = DesktopByteFormat.rate(bytesPerSec)
        let pieces = formatted.split(separator: " ", maxSplits: 1)
        if pieces.count == 2 {
            return (String(pieces[0]), String(pieces[1]))
        }
        return (formatted, "")
    }
}

struct MacOscilloscopeGraph: View {
    @Environment(\.colorScheme) private var scheme
    let samples: [TrafficSample]
    private let slotCount = 60

    var body: some View {
        let downColor = MacPalette.downloadChart(scheme)
        let upColor = MacPalette.uploadChart(scheme)
        let baseline = MacPalette.separator(scheme)
        let visible = Array(samples.suffix(slotCount))
        let padding = slotCount - visible.count
        let downValues = Array(repeating: 0.0, count: padding) + visible.map(\.downloadBytesPerSec)
        let upValues = Array(repeating: 0.0, count: padding) + visible.map(\.uploadBytesPerSec)

        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let midY = size.height * 0.56
            let topSpan = max(8, midY - 4)
            let bottomSpan = max(8, size.height - midY - 4)
            let maxDown = max(4096.0, downValues.max() ?? 0)
            let maxUp = max(4096.0, upValues.max() ?? 0)
            let slotWidth = size.width / CGFloat(slotCount)
            let barWidth = max(2.0, slotWidth * 0.54)
            let radius = min(1.4, barWidth * 0.5)
            let corner = CGSize(width: radius, height: radius)

            var line = Path()
            line.move(to: CGPoint(x: 0, y: midY))
            line.addLine(to: CGPoint(x: size.width, y: midY))
            context.stroke(line, with: .color(baseline), lineWidth: 0.6)

            var activeDown = Path()
            var idleDown = Path()
            var activeUp = Path()
            var idleUp = Path()

            for idx in 0..<slotCount {
                let x = CGFloat(idx) * slotWidth + (slotWidth - barWidth) * 0.5
                let downRatio = min(1.0, downValues[idx] / maxDown)
                let upRatio = min(1.0, upValues[idx] / maxUp)
                let isNewest = idx == slotCount - 1

                let downHeight = max(2.2, CGFloat(downRatio) * topSpan)
                let downRect = CGRect(x: x, y: midY - 1.5 - downHeight, width: barWidth, height: downHeight)
                if isNewest, downRatio > 0.01 {
                    context.fill(Path(roundedRect: downRect, cornerRadius: radius), with: .color(downColor))
                } else if downRatio > 0.03 {
                    activeDown.addRoundedRect(in: downRect, cornerSize: corner)
                } else {
                    idleDown.addRoundedRect(in: downRect, cornerSize: corner)
                }

                let upHeight = max(2.0, CGFloat(upRatio) * bottomSpan)
                let upRect = CGRect(x: x, y: midY + 1.5, width: barWidth, height: upHeight)
                if isNewest, upRatio > 0.01 {
                    context.fill(Path(roundedRect: upRect, cornerRadius: radius), with: .color(upColor))
                } else if upRatio > 0.03 {
                    activeUp.addRoundedRect(in: upRect, cornerSize: corner)
                } else {
                    idleUp.addRoundedRect(in: upRect, cornerSize: corner)
                }
            }

            context.fill(idleDown, with: .color(downColor.opacity(0.22)))
            context.fill(idleUp, with: .color(upColor.opacity(0.20)))
            context.fill(
                activeDown,
                with: .linearGradient(
                    Gradient(colors: [downColor, downColor.opacity(0.42)]),
                    startPoint: CGPoint(x: 0, y: 0),
                    endPoint: CGPoint(x: 0, y: midY)
                )
            )
            context.fill(
                activeUp,
                with: .linearGradient(
                    Gradient(colors: [upColor.opacity(0.50), upColor]),
                    startPoint: CGPoint(x: 0, y: midY),
                    endPoint: CGPoint(x: 0, y: size.height)
                )
            )
        }
        .accessibilityElement()
        .accessibilityLabel("近 60 秒上下行吞吐图")
    }
}
