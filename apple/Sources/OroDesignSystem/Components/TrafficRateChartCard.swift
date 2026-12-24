import Charts
import OroShared
import SwiftUI

public struct TrafficRateChartCard: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    private let samples: [TrafficSample]
    private let uploadTotal: UInt64
    private let downloadTotal: UInt64

    public init(samples: [TrafficSample], uploadTotal: UInt64, downloadTotal: UInt64) {
        self.samples = samples
        self.uploadTotal = uploadTotal
        self.downloadTotal = downloadTotal
    }

    public var body: some View {
        let downColor = OroPalette.downloadChart(for: colorScheme)
        let upColor = OroPalette.uploadChart(for: colorScheme)
        let latest = samples.last
        let peakRate = samples.reduce(0.0) { max($0, max($1.downloadBytesPerSec, $1.uploadBytesPerSec)) }

        VStack(alignment: .leading, spacing: OroSpacing.md) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: OroSpacing.md) {
                    rateMetric(
                        title: "下行速率",
                        rate: latest?.downloadBytesPerSec ?? 0,
                        total: downloadTotal,
                        color: downColor,
                        symbol: "arrow.down.circle.fill"
                    )
                    Divider()
                        .frame(height: 36)
                    rateMetric(
                        title: "上行速率",
                        rate: latest?.uploadBytesPerSec ?? 0,
                        total: uploadTotal,
                        color: upColor,
                        symbol: "arrow.up.circle.fill"
                    )
                }

                VStack(alignment: .leading, spacing: OroSpacing.sm) {
                    rateMetric(
                        title: "下行速率",
                        rate: latest?.downloadBytesPerSec ?? 0,
                        total: downloadTotal,
                        color: downColor,
                        symbol: "arrow.down.circle.fill"
                    )
                    rateMetric(
                        title: "上行速率",
                        rate: latest?.uploadBytesPerSec ?? 0,
                        total: uploadTotal,
                        color: upColor,
                        symbol: "arrow.up.circle.fill"
                    )
                }
            }
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: latest?.timestamp)

            if samples.count < 2 {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                        .accessibilityHidden(true)
                    Text("连接代理后展示近 60 秒实时速率曲线")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                }
                .frame(maxWidth: .infinity, minHeight: 146, maxHeight: 146)
                .background(OroPalette.subtleFill, in: RoundedRectangle(cornerRadius: OroRadius.sm))
            } else {
                chartBody(downColor: downColor, upColor: upColor, peakRate: peakRate)
                    .frame(height: 146)
            }

            if peakRate > 0 {
                HStack {
                    Text("近 60 秒峰值")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Text(ByteRateFormatter.formatDecimalRate(peakRate))
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }
        }
        .padding(.vertical, OroSpacing.xs)
    }

    private func rateMetric(
        title: String,
        rate: Double,
        total: UInt64,
        color: Color,
        symbol: String
    ) -> some View {
        HStack(spacing: OroSpacing.sm) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .font(.title3)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(ByteRateFormatter.formatDecimalRate(rate))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .contentTransition(.numericText())
                    .lineLimit(1)
                    .minimumScaleFactor(0.85)
                Text("累计 \(ByteRateFormatter.formatDecimalBytes(total))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }

    private func chartBody(downColor: Color, upColor: Color, peakRate: Double) -> some View {
        let ceiling = Self.niceRateCeiling(for: peakRate)
        return Chart {
            ForEach(samples) { sample in
                AreaMark(
                    x: .value("时间", sample.timestamp),
                    y: .value("下行", sample.downloadBytesPerSec),
                    series: .value("方向", "下行")
                )
                .interpolationMethod(.linear)
                .foregroundStyle(
                    LinearGradient(
                        colors: [downColor.opacity(0.28), downColor.opacity(0.02)],
                        startPoint: .top,
                        endPoint: .bottom
                    )
                )

                LineMark(
                    x: .value("时间", sample.timestamp),
                    y: .value("下行", sample.downloadBytesPerSec),
                    series: .value("方向", "下行")
                )
                .interpolationMethod(.linear)
                .lineStyle(StrokeStyle(lineWidth: 2, lineCap: .round, lineJoin: .round))
                .foregroundStyle(downColor)

                LineMark(
                    x: .value("时间", sample.timestamp),
                    y: .value("上行", sample.uploadBytesPerSec),
                    series: .value("方向", "上行")
                )
                .interpolationMethod(.linear)
                .lineStyle(StrokeStyle(lineWidth: 1.5, lineCap: .round, lineJoin: .round))
                .foregroundStyle(upColor)
            }
        }
        .chartXAxis(.hidden)
        .chartYScale(domain: 0...ceiling)
        .chartYAxis {
            AxisMarks(position: .trailing, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine(stroke: StrokeStyle(lineWidth: 0.5, dash: [3, 3]))
                    .foregroundStyle(.quaternary)
                AxisValueLabel {
                    if let rate = value.as(Double.self) {
                        Text(ByteRateFormatter.formatDecimalRate(rate))
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        // Disable point-by-point animations on live streams to keep scrolling fluid at 120 Hz.
        .transaction { tx in
            tx.animation = nil
        }
        .accessibilityLabel("近 60 秒实时速率趋势图")
    }

    // Quantize Y-axis headroom into clean decimal tiers matching KB/s and MB/s labels.
    private static func niceRateCeiling(for peakBytesPerSec: Double) -> Double {
        let target = max(1000, peakBytesPerSec * 1.18)
        let tiers: [Double] = [
            10000,
            50000,
            250_000,
            1_000_000,
            5_000_000,
            20_000_000,
            100_000_000,
            500_000_000,
            1_000_000_000,
        ]
        if let match = tiers.first(where: { $0 >= target }) {
            return match
        }
        return ceil(target / 250_000_000) * 250_000_000
    }
}
