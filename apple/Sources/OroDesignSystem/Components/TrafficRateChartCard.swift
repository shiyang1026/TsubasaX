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

        VStack(alignment: .leading, spacing: 12) {
            HStack(spacing: 12) {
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
            .animation(reduceMotion ? nil : .snappy(duration: 0.24), value: latest?.timestamp)

            if samples.count < 2 {
                VStack(spacing: 6) {
                    Image(systemName: "waveform.path.ecg")
                        .font(.title3)
                        .foregroundStyle(.tertiary)
                    Text("连接隧道后展示近 60 秒实时速率曲线")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .frame(maxWidth: .infinity, minHeight: 146, maxHeight: 146)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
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
                    Text(ByteRateFormatter.formatRate(peakRate))
                        .font(.caption2.monospacedDigit().weight(.medium))
                        .foregroundStyle(.secondary)
                        .contentTransition(.numericText())
                }
            }
        }
        .padding(.vertical, 4)
    }

    @ViewBuilder
    private func rateMetric(
        title: String,
        rate: Double,
        total: UInt64,
        color: Color,
        symbol: String
    ) -> some View {
        HStack(spacing: 8) {
            Image(systemName: symbol)
                .foregroundStyle(color)
                .font(.title3)
            VStack(alignment: .leading, spacing: 2) {
                Text(title)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Text(ByteRateFormatter.formatRate(rate))
                    .font(.subheadline.monospacedDigit().weight(.semibold))
                    .contentTransition(.numericText())
                    .lineLimit(1)
                Text("累计 \(ByteRateFormatter.formatBytes(total))")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .contentTransition(.numericText())
                    .lineLimit(1)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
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
                        Text(ByteRateFormatter.formatRate(rate))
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
    }

    // Quantize Y-axis headroom into binary-friendly tiers so the grid stays visually stable.
    private static func niceRateCeiling(for peakBytesPerSec: Double) -> Double {
        let target = max(1024, peakBytesPerSec * 1.18)
        let tiers: [Double] = [
            16 * 1024,
            64 * 1024,
            256 * 1024,
            1024 * 1024,
            4 * 1024 * 1024,
            16 * 1024 * 1024,
            64 * 1024 * 1024,
            256 * 1024 * 1024,
            1024 * 1024 * 1024,
        ]
        if let match = tiers.first(where: { $0 >= target }) {
            return match
        }
        return ceil(target / (256 * 1024 * 1024)) * (256 * 1024 * 1024)
    }
}
