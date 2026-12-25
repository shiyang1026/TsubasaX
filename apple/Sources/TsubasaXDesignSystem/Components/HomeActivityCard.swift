import SwiftUI
import TsubasaXShared

// Activity pulse card: dual headline rates, vertical-gradient 60-bar oscilloscope, and 3-column totals.
public struct TsubasaXActivityPulseCard: View {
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
        let downColor = TsubasaXPalette.downloadChart(for: colorScheme)
        let upColor = TsubasaXPalette.uploadChart(for: colorScheme)
        let latest = samples.last
        let peakDown = samples.reduce(0.0) { max($0, $1.downloadBytesPerSec) }
        let peakUp = samples.reduce(0.0) { max($0, $1.uploadBytesPerSec) }

        TsubasaXSurfaceCard {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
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
                .frame(minHeight: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(TsubasaXCardPressButtonStyle())
            .padding(.vertical, -10)
        } else {
            Text("活动")
                .font(.subheadline.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }

    private func dualRateRow(latest: TrafficSample?, downColor: Color, upColor: Color) -> some View {
        HStack(spacing: TsubasaXSpacing.lg) {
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

            HStack(alignment: .firstTextBaseline, spacing: 2) {
                Text(parts.number)
                    .font(.system(size: rateNumberSize, weight: .bold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                Text(parts.unit)
                    .font(.caption2.weight(.bold))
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
                    "峰值 ↓\(ByteRateFormatter.formatDecimalRate(peakDown).uppercased()) "
                        + "↑\(ByteRateFormatter.formatDecimalRate(peakUp).uppercased())"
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
        HStack(spacing: TsubasaXSpacing.sm) {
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
            return (String(pieces[0]), String(pieces[1]).uppercased())
        }
        return (formatted, "")
    }
}

public struct TsubasaXLastSessionCard: View {
    private let summary: LastSessionSummary
    private let relativeReference: Date

    public init(summary: LastSessionSummary, relativeReference: Date = Date()) {
        self.summary = summary
        self.relativeReference = relativeReference
    }

    public var body: some View {
        TsubasaXSurfaceCard {
            VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                HStack {
                    Text("上次会话")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(summary.formattedEndedAgo(relativeTo: relativeReference))
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }

                HStack(spacing: TsubasaXSpacing.md) {
                    metric(title: "时长", value: summary.formattedDuration)
                    metric(
                        title: "总流量",
                        value: ByteRateFormatter.formatDecimalBytes(summary.totalBytes)
                    )
                    metric(title: "连接峰值", value: "\(summary.peakConnections)")
                }
            }
        }
    }

    private func metric(title: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospacedDigit().weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}

private struct BidirectionalPulseGraph: View {
    let samples: [TrafficSample]
    let downloadColor: Color
    let uploadColor: Color

    private let slotCount = 60

    var body: some View {
        Canvas { context, size in
            guard size.width > 0, size.height > 0 else { return }
            let midY = size.height * 0.56
            let topSpan = max(8, midY - 3)
            let bottomSpan = max(8, size.height - midY - 3)

            let visible = Array(samples.suffix(slotCount))
            let maxDown = max(4096.0, visible.reduce(0.0) { max($0, $1.downloadBytesPerSec) })
            let maxUp = max(4096.0, visible.reduce(0.0) { max($0, $1.uploadBytesPerSec) })
            let slotWidth = size.width / CGFloat(slotCount)
            let barWidth = max(1.8, slotWidth * 0.54)
            let barRadius = min(1.0, barWidth * 0.5)
            let barCorner = CGSize(width: barRadius, height: barRadius)
            let dotRadius = min(0.9, barWidth * 0.5)
            let dotCorner = CGSize(width: dotRadius, height: dotRadius)
            let offset = slotCount - visible.count

            let downGradient = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [downloadColor, downloadColor.opacity(0.45)]),
                startPoint: CGPoint(x: 0, y: 0),
                endPoint: CGPoint(x: 0, y: midY)
            )
            let upGradient = GraphicsContext.Shading.linearGradient(
                Gradient(colors: [uploadColor.opacity(0.55), uploadColor]),
                startPoint: CGPoint(x: 0, y: midY),
                endPoint: CGPoint(x: 0, y: size.height)
            )

            var placeholderPath = Path()
            var activeDownPath = Path()
            var idleDownPath = Path()
            var activeUpPath = Path()
            var idleUpPath = Path()

            for slot in 0..<slotCount {
                let x = CGFloat(slot) * slotWidth + (slotWidth - barWidth) * 0.5
                if slot < offset {
                    placeholderPath.addRoundedRect(
                        in: CGRect(x: x, y: midY - 1.0, width: barWidth, height: 2.0),
                        cornerSize: dotCorner
                    )
                    continue
                }
                let sample = visible[slot - offset]
                let isNewest = slot == slotCount - 1
                let dnRatio = min(1.0, sample.downloadBytesPerSec / maxDown)
                let upRatio = min(1.0, sample.uploadBytesPerSec / maxUp)

                let dnHeight = max(2.2, CGFloat(dnRatio) * topSpan)
                let dnRect = CGRect(x: x, y: midY - 1.2 - dnHeight, width: barWidth, height: dnHeight)
                if isNewest, dnRatio > 0.01 {
                    context.fill(Path(roundedRect: dnRect, cornerRadius: barRadius), with: .color(downloadColor))
                } else if dnRatio > 0.01 {
                    activeDownPath.addRoundedRect(in: dnRect, cornerSize: barCorner)
                } else {
                    idleDownPath.addRoundedRect(in: dnRect, cornerSize: barCorner)
                }

                let upHeight = max(2.0, CGFloat(upRatio) * bottomSpan)
                let upRect = CGRect(x: x, y: midY + 1.2, width: barWidth, height: upHeight)
                if isNewest, upRatio > 0.01 {
                    context.fill(Path(roundedRect: upRect, cornerRadius: barRadius), with: .color(uploadColor))
                } else if upRatio > 0.01 {
                    activeUpPath.addRoundedRect(in: upRect, cornerSize: barCorner)
                } else {
                    idleUpPath.addRoundedRect(in: upRect, cornerSize: barCorner)
                }
            }

            if !placeholderPath.isEmpty {
                context.fill(placeholderPath, with: .color(.secondary.opacity(0.18)))
            }
            if !idleDownPath.isEmpty {
                context.fill(idleDownPath, with: .color(downloadColor.opacity(0.24)))
            }
            if !idleUpPath.isEmpty {
                context.fill(idleUpPath, with: .color(uploadColor.opacity(0.22)))
            }
            if !activeDownPath.isEmpty {
                context.fill(activeDownPath, with: downGradient)
            }
            if !activeUpPath.isEmpty {
                context.fill(activeUpPath, with: upGradient)
            }
        }
        .accessibilityLabel("近 60 秒双向实时速率脉动图")
    }
}
