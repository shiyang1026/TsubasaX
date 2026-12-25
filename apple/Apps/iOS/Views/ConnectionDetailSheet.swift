import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct ConnectionDetailSheet: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.dismiss) private var dismiss
    let connection: ConnectionItem

    private var liveConnection: ConnectionItem {
        appState.telemetry.connections.connections.first(where: { $0.id == connection.id }) ?? connection
    }

    private var targetHost: String {
        let host = liveConnection.host.trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty {
            return host
        }
        return liveConnection.destinationIP.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var formattedDestination: String {
        let ip = liveConnection.destinationIP.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !ip.isEmpty else { return "—" }
        let formattedIP = (ip.contains(":") && !ip.hasPrefix("[")) ? "[\(ip)]" : ip
        return liveConnection.destinationPort > 0 ? "\(formattedIP):\(liveConnection.destinationPort)" : formattedIP
    }

    var body: some View {
        let conn = liveConnection
        let hasTarget = !targetHost.isEmpty

        NavigationStack {
            ScrollView {
                VStack(spacing: 14) {
                    VStack(spacing: 6) {
                        Text(hasTarget ? targetHost : "未知目标")
                            .font(.headline)
                            .multilineTextAlignment(.center)
                            .textSelection(.enabled)
                        HStack(spacing: 6) {
                            TsubasaXCapabilityBadge(
                                conn.network.uppercased(),
                                tint: TsubasaXPalette.downloadChart(for: colorScheme)
                            )
                            TsubasaXCapabilityBadge(
                                OutboundDisplayName.displayName(for: conn.primaryOutbound),
                                tint: TsubasaXPalette.brand(for: colorScheme)
                            )
                        }
                    }
                    .padding(.top, TsubasaXSpacing.sm)

                    HStack(spacing: TsubasaXSpacing.sm) {
                        actionTile(
                            title: "代理",
                            symbol: "arrow.up.right",
                            tint: TsubasaXPalette.brand(for: colorScheme),
                            isDisabled: !hasTarget
                        ) {
                            appState.addQuickDomainRule(
                                host: targetHost,
                                outbound: TsubasaXConstants.groupDefault,
                                reject: false
                            )
                            dismiss()
                        }
                        actionTile(
                            title: "直连",
                            symbol: "arrow.forward",
                            tint: TsubasaXPalette.connected(for: colorScheme),
                            isDisabled: !hasTarget
                        ) {
                            appState.addQuickDomainRule(
                                host: targetHost,
                                outbound: TsubasaXConstants.outboundDirect,
                                reject: false
                            )
                            dismiss()
                        }
                        actionTile(
                            title: "拦截",
                            symbol: "hand.raised.fill",
                            tint: TsubasaXPalette.danger(for: colorScheme),
                            isDisabled: !hasTarget
                        ) {
                            appState.addQuickDomainRule(
                                host: targetHost,
                                outbound: TsubasaXConstants.outboundBlock,
                                reject: true
                            )
                            dismiss()
                        }
                        actionTile(
                            title: "断开",
                            symbol: "xmark",
                            tint: .secondary,
                            isDisabled: !appState.isTunnelActive
                        ) {
                            Task {
                                await appState.closeConnection(id: conn.id)
                                dismiss()
                            }
                        }
                    }

                    TsubasaXSurfaceCard {
                        HStack(spacing: TsubasaXSpacing.lg) {
                            statBlock(
                                label: "下载",
                                value: ByteRateFormatter.formatDecimalBytes(UInt64(max(0, conn.download)))
                            )
                            statBlock(
                                label: "上传",
                                value: ByteRateFormatter.formatDecimalBytes(UInt64(max(0, conn.upload)))
                            )
                        }
                    }

                    TsubasaXSurfaceCard(padding: 0) {
                        VStack(spacing: 0) {
                            detailRow("策略", OutboundDisplayName.displayName(for: conn.primaryOutbound))
                            Divider().padding(.leading, 16)
                            detailRow("命中规则", conn.rule.isEmpty ? "—" : conn.rule)
                            Divider().padding(.leading, 16)
                            detailRow("目标地址", formattedDestination)
                            Divider().padding(.leading, 16)
                            detailRow("入站", conn.inbound.isEmpty ? "—" : conn.inbound)
                        }
                    }
                }
                .padding(.horizontal, TsubasaXSpacing.lg)
                .padding(.bottom, TsubasaXSpacing.xl)
            }
            .background(TsubasaXPalette.canvasBackground(for: colorScheme))
            .navigationTitle("连接详情")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") { dismiss() }
                }
            }
        }
    }

    private func actionTile(
        title: String,
        symbol: String,
        tint: Color,
        isDisabled: Bool = false,
        action: @escaping @MainActor () -> Void
    ) -> some View {
        Button(action: action) {
            VStack(spacing: 6) {
                Image(systemName: symbol)
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(isDisabled ? Color.secondary : tint)
                    .frame(height: 18)
                Text(title)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(isDisabled ? .tertiary : .primary)
            }
            .frame(maxWidth: .infinity, minHeight: 54)
            .padding(.vertical, 8)
            .background(
                TsubasaXPalette.cardSurface(for: colorScheme),
                in: RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: TsubasaXRadius.tile, style: .continuous)
                    .strokeBorder(
                        colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.04),
                        lineWidth: 0.5
                    )
            )
            .opacity(isDisabled ? 0.5 : 1)
        }
        .buttonStyle(TsubasaXCardPressButtonStyle())
        .disabled(isDisabled)
    }

    private func statBlock(label: String, value: String) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
            Text(value)
                .font(.headline.monospacedDigit())
                .contentTransition(.numericText())
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: true, vertical: false)
            Spacer(minLength: 4)
            Text(value)
                .font(.subheadline.monospacedDigit())
                .foregroundStyle(.primary)
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .padding(.horizontal, TsubasaXSpacing.lg)
        .padding(.vertical, 12)
    }
}
