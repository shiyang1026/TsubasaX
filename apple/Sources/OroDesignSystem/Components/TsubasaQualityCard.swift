import OroShared
import SwiftUI

public struct TsubasaQualityCard: View {
    @Environment(\.colorScheme) private var colorScheme
    private let telemetry: TsubasaOutboundTelemetry?
    private let memoryStats: MemoryStatsSnapshot

    public init(telemetry: TsubasaOutboundTelemetry?, memoryStats: MemoryStatsSnapshot) {
        self.telemetry = telemetry
        self.memoryStats = memoryStats
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("tsubasa 链路质量", systemImage: "bolt.shield.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                channelBadge
            }

            if let telemetry {
                LazyVGrid(
                    columns: [
                        GridItem(.flexible(), alignment: .leading),
                        GridItem(.flexible(), alignment: .leading),
                    ],
                    spacing: 8
                ) {
                    metricCell(
                        label: "实时 / 最小 RTT",
                        value: formatRTT(telemetry.rttMS, minRTT: telemetry.minRTTMS),
                        symbol: "timer"
                    )
                    metricCell(
                        label: "丢包率",
                        value: String(format: "%.2f%%", telemetry.lossRate * 100),
                        symbol: "waveform.path.ecg"
                    )
                    metricCell(
                        label: "FEC 修复率",
                        value: telemetry.fecEnabled
                            ? String(format: "%.2f%%", telemetry.fecRepairRate * 100)
                            : "已关闭",
                        symbol: "checkmark.shield"
                    )
                    metricCell(
                        label: "后量子握手",
                        value: telemetry.secured ? "X25519 + ML-KEM" : "待握手",
                        symbol: "lock.shield.fill"
                    )
                }

                if telemetry.isDegraded {
                    Label(
                        "当前处于 TCP/TLS 回落或高丢包状态，建议检查运营商 UDP 限速或切换节点",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(OroPalette.accent(for: colorScheme))
                }
            } else {
                Text("连接代理并产生流量后展示实时链路 RTT、丢包与 FEC 修复统计")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Divider()

            memoryHealthRow
        }
        .padding(.vertical, 4)
    }

    private var memoryHealthRow: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Label("扩展内存占用", systemImage: "memorychip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(memoryFootprintSummary)
                    .font(.caption.monospacedDigit().weight(.medium))
                    .foregroundStyle(memoryTint)
                    .contentTransition(.numericText())
            }

            ProgressView(value: memoryUsageRatio)
                .tint(memoryBarColor)
                .scaleEffect(x: 1, y: 0.75, anchor: .center)
                .accessibilityLabel("扩展内存使用比例")
                .accessibilityValue(memoryFootprintSummary)
        }
    }

    @ViewBuilder
    private var channelBadge: some View {
        let (title, color) = channelDescription
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(color)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(color.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
    }

    private var channelDescription: (String, Color) {
        guard let telemetry else {
            return ("未激活", .secondary)
        }
        if telemetry.quiesced {
            return ("空闲休眠", .secondary)
        }
        switch telemetry.channelMode {
        case "udp_streams_bbr":
            return ("UDP · BBR", OroPalette.statusColor(for: .connected, colorScheme: colorScheme))
        case "udp_packet":
            return ("UDP · Packet", OroPalette.statusColor(for: .connected, colorScheme: colorScheme))
        case "tcp_tls", "tcp":
            return ("TCP 回落", OroPalette.accent(for: colorScheme))
        case "faketcp":
            return ("FakeTCP", OroPalette.uploadChart(for: colorScheme))
        default:
            return (telemetry.channelMode.uppercased(), OroPalette.uploadChart(for: colorScheme))
        }
    }
}

extension TsubasaQualityCard {
    private var memoryUsageRatio: Double {
        let limit = Double(OroConstants.extensionMemoryHardLimitBytes)
        guard limit > 0, memoryStats.processFootprint > 0 else { return 0 }
        return min(1, max(0, Double(memoryStats.processFootprint) / limit))
    }

    private var memoryFootprintSummary: String {
        guard memoryStats.processFootprint > 0 else { return "—" }
        let used = ByteRateFormatter.formatBytes(memoryStats.processFootprint)
        return "\(used) / \(OroConstants.extensionMemoryHardLimitMiB) MiB（\(memoryStats.numGoroutine) 协程）"
    }

    private var memoryTint: Color {
        if memoryStats.processFootprint >= UInt64(OroConstants.extensionMemoryCriticalBytes) {
            return OroPalette.errorColor(for: colorScheme)
        }
        if memoryStats.processFootprint >= UInt64(OroConstants.extensionMemoryWarningBytes) {
            return OroPalette.accent(for: colorScheme)
        }
        return .secondary
    }

    private var memoryBarColor: Color {
        let targetBudget: UInt64 = 30 * 1024 * 1024
        if memoryStats.processFootprint >= UInt64(OroConstants.extensionMemoryCriticalBytes) {
            return OroPalette.errorColor(for: colorScheme)
        }
        if memoryStats.processFootprint >= targetBudget {
            return OroPalette.accent(for: colorScheme)
        }
        return OroPalette.statusColor(for: .connected, colorScheme: colorScheme)
    }

    private func metricCell(label: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(label, systemImage: symbol)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .labelStyle(.titleAndIcon)
                .lineLimit(1)
            Text(value)
                .font(.subheadline.monospacedDigit().weight(.semibold))
                .contentTransition(.numericText())
                .lineLimit(1)
                .minimumScaleFactor(0.85)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(.quaternary.opacity(0.4), in: RoundedRectangle(cornerRadius: 8))
    }

    private func formatRTT(_ rtt: Double, minRTT: Double) -> String {
        if rtt <= 0, minRTT <= 0 {
            return "—"
        }
        if minRTT > 0 {
            return String(format: "%.0f / %.0f ms", rtt, minRTT)
        }
        return String(format: "%.0f ms", rtt)
    }
}
