import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore

struct OverviewServiceProbeCard: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    @State private var expanded = false

    private let columns = Array(repeating: GridItem(.flexible(), spacing: 10), count: 4)

    var body: some View {
        let visible = expanded
            ? appState.serviceProbeResults
            : appState.serviceProbeResults.filter(\.pinnedOnOverview)
        MacCard(padding: 15) {
            VStack(alignment: .leading, spacing: 11) {
                HStack(spacing: 8) {
                    Text("服务连通与解锁探测")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                    Text(appState.isActive ? "经本地代理" : "直连模式")
                        .font(.system(size: 10.5))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                    Spacer()
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            expanded.toggle()
                        }
                    } label: {
                        Text(expanded ? "收起" : "全部 \(appState.serviceProbeResults.count) 项")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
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

                LazyVGrid(columns: columns, spacing: 8) {
                    ForEach(visible) { item in
                        serviceTile(item)
                    }
                }
            }
        }
    }

    private func serviceTile(_ item: ServiceProbeResult) -> some View {
        let shape = RoundedRectangle(cornerRadius: 8, style: .continuous)
        return Button {
            Task { await appState.probeSingleService(id: item.id) }
        } label: {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 5) {
                    Text(item.name)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    if let region = item.region, !region.isEmpty {
                        Text(region)
                            .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                            .foregroundStyle(MacPalette.brand(scheme))
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(MacPalette.brand(scheme).opacity(0.12), in: Capsule())
                    }
                }
                HStack(spacing: 5) {
                    if case .checking = item.status {
                        ProgressView()
                            .controlSize(.mini)
                    } else {
                        Circle()
                            .fill(statusColor(item.status))
                            .frame(width: 6, height: 6)
                    }
                    Text(item.status.displayText)
                        .font(.system(size: 11, weight: .medium).monospacedDigit())
                        .foregroundStyle(statusTextColor(item.status))
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MacPalette.insetFill(scheme), in: shape)
            .overlay(shape.strokeBorder(MacPalette.separator(scheme), lineWidth: 0.6))
            .contentShape(shape)
        }
        .buttonStyle(MacPressableStyle())
        .disabled(item.status == .checking)
        .help(tooltip(for: item))
    }

    private func statusColor(_ status: ServiceProbeStatus) -> Color {
        switch status {
        case .untested, .checking:
            return MacPalette.tertiaryText(scheme)
        case let .available(latencyMS):
            return MacPalette.latency(latencyMS, scheme)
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

    private func tooltip(for item: ServiceProbeResult) -> String {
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
