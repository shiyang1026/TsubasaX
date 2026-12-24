import OroShared
import SwiftUI

// Surge-grade horizontal control bar: live tabular uptime on the left, crisp tactile power button on the right.
public struct OroTunnelStatusBar: View {
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .title3) private var headlineSize: CGFloat = 22
    @State private var tapCounter = 0

    private let state: ConnectionLifecycleState
    private let isTCPFallback: Bool
    private let connectedSince: Date?
    private let activeNodeCount: Int
    private let isTransitioning: Bool
    private let onToggle: @MainActor () -> Void

    public init(
        state: ConnectionLifecycleState,
        isTCPFallback: Bool,
        connectedSince: Date?,
        activeNodeCount: Int,
        isTransitioning: Bool,
        onToggle: @escaping @MainActor () -> Void
    ) {
        self.state = state
        self.isTCPFallback = isTCPFallback
        self.connectedSince = connectedSince
        self.activeNodeCount = activeNodeCount
        self.isTransitioning = isTransitioning
        self.onToggle = onToggle
    }

    private var isActive: Bool {
        state == .connected || state == .degraded
    }

    private var dotColor: Color {
        if state == .connected, isTCPFallback {
            return OroPalette.warning(for: colorScheme)
        }
        return OroPalette.statusColor(for: state, colorScheme: colorScheme)
    }

    public var body: some View {
        OroSurfaceCard(padding: 15) {
            HStack(spacing: OroSpacing.md) {
                HStack(spacing: 12) {
                    Circle()
                        .fill(dotColor)
                        .frame(width: 8, height: 8)
                        .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 2) {
                        primaryHeadline
                            .font(.system(size: headlineSize, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.primary)
                            .contentTransition(.numericText())

                        Text(subtitleText)
                            .font(.caption.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
                .accessibilityElement(children: .combine)

                Spacer(minLength: OroSpacing.sm)

                powerButton
            }
        }
    }

    @ViewBuilder
    private var primaryHeadline: some View {
        if isActive {
            if let since = connectedSince {
                Text(since, style: .timer)
            } else {
                Text(state.displayTitle(isTCPFallback: isTCPFallback))
            }
        } else if isTransitioning {
            Text(state.displayTitle(isTCPFallback: isTCPFallback))
        } else if activeNodeCount == 0 {
            Text("未配置")
        } else {
            Text("未连接")
        }
    }

    private var subtitleText: String {
        if isActive {
            return state.displayTitle(isTCPFallback: isTCPFallback)
        }
        if isTransitioning {
            return "正在处理"
        }
        if activeNodeCount == 0 {
            return "导入节点后即可连接"
        }
        return "\(activeNodeCount) 个可用节点"
    }

    private var powerButton: some View {
        let isDisabled = isTransitioning || (!isActive && activeNodeCount == 0)
        let buttonFill: Color = if isActive {
            colorScheme == .dark ? .white : OroPalette.connected(for: colorScheme)
        } else if isTransitioning {
            OroPalette.badgeBlue(for: colorScheme)
        } else if activeNodeCount == 0 {
            OroPalette.tileSurface(for: colorScheme)
        } else {
            OroPalette.brand(for: colorScheme)
        }
        let iconColor: Color = if isActive, colorScheme == .dark {
            OroPalette.badgeBlue(for: colorScheme)
        } else if !isActive, activeNodeCount == 0 {
            .secondary
        } else if !isActive, !isTransitioning, colorScheme == .dark {
            .black
        } else {
            .white
        }

        return Button {
            tapCounter += 1
            onToggle()
        } label: {
            ZStack {
                Circle()
                    .fill(buttonFill)
                    .frame(width: 44, height: 44)

                if isTransitioning {
                    ProgressView()
                        .tint(.white)
                        .controlSize(.small)
                } else {
                    Image(systemName: "power")
                        .font(.system(size: 18, weight: .bold))
                        .foregroundStyle(iconColor)
                }
            }
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .sensoryFeedback(.impact(weight: .medium), trigger: tapCounter)
        .accessibilityLabel(isActive ? "停止代理" : "启动代理")
    }
}

// Surge 6 inspired Activity card: dual headline rates, bi-directional mirror pulse bar chart, and 3-column summary.
public struct OroActivityPulseCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @ScaledMetric(relativeTo: .title2) private var rateNumberSize: CGFloat = 26
    private let samples: [TrafficSample]
    private let downloadTotal: UInt64
    private let uploadTotal: UInt64
    private let activeConnections: Int
    private let onOpenActivity: (@MainActor () -> Void)?

    public init(
        samples: [TrafficSample],
        downloadTotal: UInt64,
        uploadTotal: UInt64,
        activeConnections: Int,
        onOpenActivity: (@MainActor () -> Void)? = nil
    ) {
        self.samples = samples
        self.downloadTotal = downloadTotal
        self.uploadTotal = uploadTotal
        self.activeConnections = activeConnections
        self.onOpenActivity = onOpenActivity
    }

    public var body: some View {
        let downColor = OroPalette.downloadChart(for: colorScheme)
        let upColor = OroPalette.uploadChart(for: colorScheme)
        let latest = samples.last
        let peakDown = samples.reduce(0.0) { max($0, $1.downloadBytesPerSec) }
        let peakUp = samples.reduce(0.0) { max($0, $1.uploadBytesPerSec) }

        OroSurfaceCard {
            VStack(alignment: .leading, spacing: OroSpacing.md) {
                headerRow
                dualRateRow(latest: latest, downColor: downColor, upColor: upColor)
                BidirectionalPulseGraph(
                    samples: samples,
                    downloadColor: downColor,
                    uploadColor: upColor
                )
                .frame(height: 82)

                axisFooter(peakDown: peakDown, peakUp: peakUp)

                bottomSummaryStrip
                    .padding(.top, 2)
            }
        }
    }

    @ViewBuilder
    private var headerRow: some View {
        if let onOpenActivity {
            Button(action: onOpenActivity) {
                HStack(spacing: 4) {
                    Text("活动")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
        } else {
            Text("活动")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private func dualRateRow(latest: TrafficSample?, downColor: Color, upColor: Color) -> some View {
        HStack(spacing: OroSpacing.lg) {
            rateColumn(
                label: "下载",
                arrow: "arrow.down",
                rate: latest?.downloadBytesPerSec ?? 0,
                color: downColor
            )
            rateColumn(
                label: "上传",
                arrow: "arrow.up",
                rate: latest?.uploadBytesPerSec ?? 0,
                color: upColor
            )
        }
    }

    private func rateColumn(label: String, arrow: String, rate: Double, color: Color) -> some View {
        let parts = splitRate(rate)
        return VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 3) {
                Image(systemName: arrow)
                    .font(.caption2.weight(.bold))
                Text(label)
                    .font(.caption.weight(.medium))
            }
            .foregroundStyle(color)

            HStack(alignment: .firstTextBaseline, spacing: 3) {
                Text(parts.number)
                    .font(.system(size: rateNumberSize, weight: .bold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                Text(parts.unit)
                    .font(.footnote.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
            .lineLimit(1)
            .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func axisFooter(peakDown: Double, peakUp: Double) -> some View {
        HStack {
            Text("-60s")
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            if peakDown > 0 || peakUp > 0 {
                Text(
                    "峰值 ↓\(ByteRateFormatter.formatDecimalRate(peakDown)) "
                        + "↑\(ByteRateFormatter.formatDecimalRate(peakUp))"
                )
                .lineLimit(1)
                .minimumScaleFactor(0.75)
            } else {
                Text("实时吞吐")
            }
            Spacer(minLength: 4)
            Text("现在")
                .fixedSize(horizontal: true, vertical: false)
        }
        .font(.caption2.monospacedDigit())
        .foregroundStyle(.tertiary)
    }

    private var bottomSummaryStrip: some View {
        HStack(spacing: OroSpacing.sm) {
            summaryMetric(title: "总下载", value: ByteRateFormatter.formatDecimalBytes(downloadTotal))
            summaryMetric(title: "总上传", value: ByteRateFormatter.formatDecimalBytes(uploadTotal))
            summaryMetric(title: "活跃连接", value: "\(activeConnections)")
        }
    }

    private func summaryMetric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func splitRate(_ bytesPerSec: Double) -> (number: String, unit: String) {
        let formatted = ByteRateFormatter.formatDecimalRate(bytesPerSec)
        let pieces = formatted.split(separator: " ", maxSplits: 1)
        if pieces.count == 2 {
            return (String(pieces[0]), String(pieces[1]))
        }
        return (formatted, "")
    }
}

private struct BidirectionalPulseGraph: View {
    let samples: [TrafficSample]
    let downloadColor: Color
    let uploadColor: Color

    private let slotCount = 60

    var body: some View {
        Canvas { context, size in
            let midY = size.height * 0.56
            let topSpan = max(8, midY - 3)
            let bottomSpan = max(8, size.height - midY - 3)

            let visible = Array(samples.suffix(slotCount))
            let maxDown = max(4096.0, visible.reduce(0.0) { max($0, $1.downloadBytesPerSec) })
            let maxUp = max(4096.0, visible.reduce(0.0) { max($0, $1.uploadBytesPerSec) })
            let slotWidth = size.width / CGFloat(slotCount)
            let barWidth = max(1.8, slotWidth * 0.54)
            let offset = slotCount - visible.count

            for slot in 0..<slotCount {
                let x = CGFloat(slot) * slotWidth + (slotWidth - barWidth) * 0.5
                if slot < offset {
                    let dotRect = CGRect(x: x, y: midY - 1.0, width: barWidth, height: 2.0)
                    context.fill(
                        Path(roundedRect: dotRect, cornerRadius: 0.9),
                        with: .color(.secondary.opacity(0.18))
                    )
                    continue
                }
                let sample = visible[slot - offset]
                let dnRatio = min(1.0, sample.downloadBytesPerSec / maxDown)
                let upRatio = min(1.0, sample.uploadBytesPerSec / maxUp)

                let dnHeight = max(2.2, CGFloat(dnRatio) * topSpan)
                let dnRect = CGRect(x: x, y: midY - 1.0 - dnHeight, width: barWidth, height: dnHeight)
                context.fill(
                    Path(roundedRect: dnRect, cornerRadius: 1.0),
                    with: .color(downloadColor.opacity(dnRatio > 0.01 ? 0.94 : 0.24))
                )

                let upHeight = max(2.0, CGFloat(upRatio) * bottomSpan)
                let upRect = CGRect(x: x, y: midY + 1.0, width: barWidth, height: upHeight)
                context.fill(
                    Path(roundedRect: upRect, cornerRadius: 1.0),
                    with: .color(uploadColor.opacity(upRatio > 0.01 ? 0.90 : 0.22))
                )
            }
        }
        .accessibilityLabel("近 60 秒双向实时速率脉动图")
    }
}
