import OroShared
import SwiftUI

public struct LinkQualityCard: View {
    private struct ChannelDescriptor {
        let title: String
        let symbol: String
        let color: Color
    }

    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private let telemetry: TsubasaOutboundTelemetry?
    private let memoryStats: MemoryStatsSnapshot

    public init(telemetry: TsubasaOutboundTelemetry?, memoryStats: MemoryStatsSnapshot) {
        self.telemetry = telemetry
        self.memoryStats = memoryStats
    }

    public var body: some View {
        let columnCount = dynamicTypeSize.isAccessibilitySize ? 1 : 2
        let columns = Array(repeating: GridItem(.flexible(), alignment: .leading), count: columnCount)

        VStack(alignment: .leading, spacing: OroSpacing.md) {
            HStack {
                Label("链路质量", systemImage: "bolt.shield.fill")
                    .font(.subheadline.weight(.semibold))
                Spacer()
                channelBadge
            }

            if let telemetry {
                LazyVGrid(columns: columns, spacing: OroSpacing.sm) {
                    metricCell(
                        label: "延迟（实时 / 最低）",
                        value: formatRTT(telemetry.rttMS, minRTT: telemetry.minRTTMS),
                        symbol: "timer"
                    )
                    metricCell(
                        label: "丢包率",
                        value: String(format: "%.2f%%", telemetry.lossRate * 100),
                        symbol: "waveform.path.ecg"
                    )
                    metricCell(
                        label: "纠错修复",
                        value: telemetry.fecEnabled
                            ? String(format: "%.2f%%", telemetry.fecRepairRate * 100)
                            : "已关闭",
                        symbol: "checkmark.shield"
                    )
                    metricCell(
                        label: "安全握手",
                        value: telemetry.secured ? "已加密" : "待建立",
                        symbol: "lock.shield.fill"
                    )
                }

                if telemetry.isDegraded {
                    Label(
                        "当前链路出现波动或已切换为兼容模式，如访问变慢可尝试切换其他节点。",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.caption)
                    .foregroundStyle(OroPalette.warning(for: colorScheme))
                }
            } else {
                Text("连接代理并产生流量后展示实时延迟、丢包与链路质量统计")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }

            Divider()

            memoryHealthRow
        }
        .padding(.vertical, OroSpacing.xs)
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
                .accessibilityLabel("扩展内存使用比例")
                .accessibilityValue(memoryFootprintSummary)
        }
    }

    @ViewBuilder
    private var channelBadge: some View {
        let info = channelDescriptor
        HStack(spacing: 4) {
            Image(systemName: info.symbol)
                .font(.caption2.weight(.semibold))
                .accessibilityHidden(true)
            Text(info.title)
                .font(.caption2.weight(.semibold))
        }
        .foregroundStyle(info.color)
        .padding(.horizontal, 8)
        .padding(.vertical, 3)
        .background(info.color.opacity(colorScheme == .dark ? 0.18 : 0.12), in: Capsule())
    }

    private var channelDescriptor: ChannelDescriptor {
        guard let telemetry else {
            return ChannelDescriptor(title: "未激活", symbol: "minus.circle", color: .secondary)
        }
        if telemetry.quiesced {
            return ChannelDescriptor(title: "空闲节能", symbol: "moon.zzz.fill", color: .secondary)
        }
        if telemetry.activeTransport == "faketcp" {
            return ChannelDescriptor(
                title: "伪装通道",
                symbol: "shield.lefthalf.filled",
                color: OroPalette.transitioning(for: colorScheme)
            )
        }
        switch telemetry.channelMode {
        case "idle":
            return ChannelDescriptor(title: "待机空闲", symbol: "moon.zzz.fill", color: .secondary)
        case "udp_streams_bbr", "udp_packet":
            return ChannelDescriptor(
                title: "高速通道",
                symbol: "bolt.fill",
                color: OroPalette.connected(for: colorScheme)
            )
        case "tcp_tls", "tcp":
            return ChannelDescriptor(
                title: "兼容模式",
                symbol: "exclamationmark.triangle.fill",
                color: OroPalette.warning(for: colorScheme)
            )
        default:
            return ChannelDescriptor(
                title: "已建立",
                symbol: "checkmark.circle.fill",
                color: OroPalette.transitioning(for: colorScheme)
            )
        }
    }
}

extension LinkQualityCard {
    private var memoryUsageRatio: Double {
        let limit = Double(OroConstants.extensionMemoryHardLimitBytes)
        guard limit > 0, memoryStats.processFootprint > 0 else { return 0 }
        return min(1, max(0, Double(memoryStats.processFootprint) / limit))
    }

    private var memoryFootprintSummary: String {
        guard memoryStats.processFootprint > 0 else { return "—" }
        let used = ByteRateFormatter.formatBytes(memoryStats.processFootprint)
        return "\(used) / \(OroConstants.extensionMemoryHardLimitMiB) MiB"
    }

    private var memoryTint: Color {
        if memoryStats.processFootprint >= UInt64(OroConstants.extensionMemoryCriticalBytes) {
            return OroPalette.danger(for: colorScheme)
        }
        if memoryStats.processFootprint >= UInt64(OroConstants.extensionMemoryWarningBytes) {
            return OroPalette.warning(for: colorScheme)
        }
        return .secondary
    }

    private var memoryBarColor: Color {
        let targetBudget: UInt64 = 30 * 1024 * 1024
        if memoryStats.processFootprint >= UInt64(OroConstants.extensionMemoryCriticalBytes) {
            return OroPalette.danger(for: colorScheme)
        }
        if memoryStats.processFootprint >= targetBudget {
            return OroPalette.warning(for: colorScheme)
        }
        return OroPalette.connected(for: colorScheme)
    }

    private func metricCell(label: String, value: String, symbol: String) -> some View {
        VStack(alignment: .leading, spacing: OroSpacing.xs) {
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
        .padding(.vertical, OroSpacing.sm)
        .background(OroPalette.subtleFill, in: RoundedRectangle(cornerRadius: OroRadius.sm))
        .accessibilityElement(children: .combine)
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
