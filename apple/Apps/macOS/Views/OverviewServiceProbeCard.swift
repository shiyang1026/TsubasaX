import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore

struct OverviewServiceProbeCard: View {
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let appState: MacAppState
    @State private var expanded = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    var body: some View {
        let visible = expanded
            ? appState.serviceProbeResults
            : appState.serviceProbeResults.filter(\.pinnedOnOverview)
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                MacCardHeader(
                    "服务连通与解锁探测",
                    subtitle: appState.isActive ? "经本地代理" : "直连模式"
                ) {
                    HStack(spacing: 10) {
                        Button {
                            withAnimation(reduceMotion ? nil : .snappy(duration: 0.2)) {
                                expanded.toggle()
                            }
                        } label: {
                            HStack(spacing: 3) {
                                Text(
                                    expanded
                                        ? "收起"
                                        : "全部 \(String(appState.serviceProbeResults.count)) 项"
                                )
                                Image(systemName: expanded ? "chevron.up" : "chevron.down")
                                    .font(.system(size: 9, weight: .semibold))
                            }
                            .font(.system(size: 11.5, weight: .medium))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)

                        MacSmallButton(
                            title: appState.isProbingServices ? "检测中…" : "检测全部",
                            systemImage: "waveform.path.ecg"
                        ) {
                            Task { await appState.probeAllServices() }
                        }
                        .disabled(appState.isProbingServices)
                    }
                }

                LazyVGrid(columns: columns, spacing: 10) {
                    ForEach(visible) { item in
                        ServiceProbeTile(item: item) {
                            Task { await appState.probeSingleService(id: item.id) }
                        }
                    }
                }
            }
        }
    }
}

private struct ServiceProbeTile: View {
    private static let slowServiceLatencyThresholdMS = 1500
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let item: ServiceProbeResult
    let onProbe: () -> Void

    var body: some View {
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)
        let isChecking = item.status == .checking

        Button(action: onProbe) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 6) {
                    Text(item.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let region = item.region, !region.isEmpty {
                        Text(verbatim: region)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MacPalette.brand(scheme))
                            .padding(.horizontal, 5.5)
                            .padding(.vertical, 1.5)
                            .background(
                                MacPalette.brand(scheme).opacity(scheme == .dark ? 0.18 : 0.11),
                                in: Capsule()
                            )
                            .fixedSize(horizontal: true, vertical: false)
                    }
                }

                HStack(spacing: 5) {
                    if isChecking {
                        ProgressView()
                            .controlSize(.mini)
                            .scaleEffect(0.85)
                    } else {
                        Image(systemName: statusSymbol(item.status))
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(statusColor(item.status))
                            .accessibilityHidden(true)
                    }
                    Text(verbatim: item.status.displayText)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(statusTextColor(item.status))
                        .contentTransition(.numericText())
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 11)
            .padding(.vertical, 9)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .background(
                isHovered && !isChecking ? MacPalette.subtleFill(scheme) : MacPalette.insetFill(scheme),
                in: shape
            )
            .overlay(
                shape.strokeBorder(
                    isHovered && !isChecking
                        ? MacPalette.brand(scheme).opacity(0.35)
                        : MacPalette.separator(scheme),
                    lineWidth: isHovered && !isChecking ? 0.9 : 0.6
                )
            )
            .contentShape(shape)
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .disabled(isChecking)
        .onHover { isHovered = $0 }
        .help(tooltip)
        .accessibilityElement(children: .combine)
        .accessibilityLabel("\(item.name)，\(item.status.displayText)")
    }

    private func statusSymbol(_ status: ServiceProbeStatus) -> String {
        switch status {
        case .untested, .checking:
            return "circle.dashed"
        case .available:
            return "checkmark.circle.fill"
        case .originalsOnly, .regionUnsupported:
            return "exclamationmark.triangle.fill"
        case .blocked, .failed:
            return "xmark.circle.fill"
        }
    }

    private func statusColor(_ status: ServiceProbeStatus) -> Color {
        switch status {
        case .untested, .checking:
            return MacPalette.tertiaryText(scheme)
        case let .available(latencyMS):
            return latencyMS >= Self.slowServiceLatencyThresholdMS
                ? MacPalette.warning(scheme)
                : MacPalette.connected(scheme)
        case .originalsOnly, .regionUnsupported:
            return MacPalette.warning(scheme)
        case .blocked, .failed:
            return MacPalette.danger(scheme)
        }
    }

    private func statusTextColor(_ status: ServiceProbeStatus) -> Color {
        switch status {
        case .untested:
            return MacPalette.tertiaryText(scheme)
        case .checking:
            return MacPalette.secondaryText(scheme)
        case .available:
            return MacPalette.primaryText(scheme)
        case .originalsOnly, .regionUnsupported:
            return MacPalette.warning(scheme)
        case .blocked, .failed:
            return MacPalette.danger(scheme)
        }
    }

    private var tooltip: String {
        var parts = ["点击重新检测 \(item.name)"]
        if let region = item.region, !region.isEmpty {
            parts.append("地区：\(region)")
        }
        if let ip = item.exitIP, !ip.isEmpty {
            parts.append("出口 IP：\(ip)")
        }
        return parts.joined(separator: " · ")
    }
}
