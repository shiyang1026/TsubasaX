import SwiftUI
import TsubasaXShared

extension TsubasaXLinkTelemetryDetailsView {
    var transportDisclosureSection: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
            Button {
                withAnimation(reduceMotion ? .easeInOut(duration: 0.16) : .snappy(duration: 0.24)) {
                    isTransportDetailsExpanded.toggle()
                }
            } label: {
                HStack(spacing: TsubasaXSpacing.sm) {
                    Image(systemName: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityHidden(true)

                    Text("底层传输详情")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.secondary)

                    if !details.paths.isEmpty {
                        TsubasaXCapabilityBadge("\(details.paths.count) 路径", tint: .secondary)
                    }

                    Spacer(minLength: 4)

                    Image(systemName: "chevron.down")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                        .rotationEffect(.degrees(isTransportDetailsExpanded ? 180 : 0))
                }
                .padding(.horizontal, 12)
                .frame(minHeight: 40)
                .background(
                    TsubasaXPalette.tileSurface(for: colorScheme),
                    in: RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isTransportDetailsExpanded ? "收起底层传输详情" : "展开底层传输详情")

            if isTransportDetailsExpanded {
                VStack(alignment: .leading, spacing: TsubasaXSpacing.md) {
                    lowLevelParameterGrid

                    if !details.paths.isEmpty {
                        pathsSection
                    }

                    if details.hasRelayChain {
                        hopsSection
                    }

                    if details.hasLookCutSites {
                        lookCutSitesSection
                    }

                    if !details.scorecard.isEmpty {
                        scorecardDisclosure
                    }
                }
                .padding(.top, 2)
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    private var lowLevelParameterGrid: some View {
        Grid(
            alignment: .topLeading,
            horizontalSpacing: TsubasaXSpacing.sm,
            verticalSpacing: TsubasaXSpacing.sm
        ) {
            GridRow {
                compactInfoTile(
                    title: "丢包窗口 / MaxWire",
                    value: "\(TsubasaTelemetryFormatter.sizeWindow(details.sizeWindow)) · "
                        + TsubasaTelemetryFormatter.wireSize(details.maxWire)
                )
                compactInfoTile(
                    title: fecTitle,
                    value: fecValue,
                    footnote: details.fecEnabled && details.fecRecovered > 0 ? "已恢复 \(details.fecRecovered) 包" : nil
                )
            }
            GridRow {
                compactInfoTile(
                    title: "AnyTLS 回退",
                    value: fallbackSummaryValue,
                    valueTint: details.fallbackState == .anyTLSFallback
                        ? TsubasaXPalette.warning(for: colorScheme)
                        : .primary
                )
                compactInfoTile(
                    title: "HTTP/3 降级",
                    value: "\(details.http3DowngradeCount) 次",
                    valueTint: details.http3DowngradeCount > 0
                        ? TsubasaXPalette.warning(for: colorScheme)
                        : .primary
                )
            }
        }
    }

    private var fecTitle: String {
        if details.harqEnabled {
            return "FEC · HARQ"
        }
        return details.fecEnabled ? "FEC 纠错" : "FEC / HARQ"
    }

    private var fecValue: String {
        guard details.fecEnabled else { return "未启用" }
        if let rate = details.fecRecoveryRate {
            return "恢复 \(TsubasaTelemetryFormatter.percent(rate))"
        }
        return details.harqEnabled ? "HARQ 就绪" : "已启用"
    }

    private var fallbackSummaryValue: String {
        switch details.fallbackState {
        case .anyTLSFallback:
            return "回退中 · \(details.fallbackCount) 次"
        case .anyTLSOnly:
            return "纯 AnyTLS"
        case .native:
            return details.fallbackCount > 0 ? "原生 · 曾回退 \(details.fallbackCount) 次" : "原生 · 0 次"
        }
    }

    private func compactInfoTile(
        title: String,
        value: String,
        footnote: String? = nil,
        valueTint: Color = .primary
    ) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(title)
                .font(.caption2)
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Text(value)
                .font(.caption.weight(.semibold).monospacedDigit())
                .foregroundStyle(valueTint)
                .lineLimit(1)
                .minimumScaleFactor(0.8)
            Spacer(minLength: 0)
            if let footnote, !footnote.isEmpty {
                Text(footnote)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(
            TsubasaXPalette.tileSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }

    private var pathsSection: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.sm) {
            HStack {
                Text("多路径健康")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("活跃 \(details.activePathCount)/\(details.paths.count)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
            }

            VStack(spacing: TsubasaXSpacing.sm) {
                ForEach(details.paths, id: \.id) { path in
                    pathHealthRow(path)
                }
            }
        }
    }

    private func pathHealthRow(_ path: TsubasaPathTelemetry) -> some View {
        let tint = pathTint(path.state)
        let stateTitle = TsubasaTelemetryFormatter.pathStateTitle(path.state)
        let rttText = TsubasaTelemetryFormatter.rtt(path.rttMS)
        let upLoss = TsubasaTelemetryFormatter.percent(path.knownOutboundLoss)
        let downLoss = TsubasaTelemetryFormatter.percent(path.knownInboundLoss)
        let healthRatio = pathHealthRatio(path)

        return VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Text("P\(path.id)")
                    .font(.caption2.monospaced().weight(.bold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(
                        Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.07),
                        in: Capsule()
                    )

                TsubasaXStatusPill(
                    stateTitle,
                    symbol: TsubasaTelemetryFormatter.pathStateSymbol(path.state),
                    tint: tint
                )

                if path.pressed == true {
                    TsubasaXCapabilityBadge("饱和", tint: TsubasaXPalette.warning(for: colorScheme))
                }

                Spacer(minLength: 4)

                Text("\(rttText) · ↑\(upLoss) ↓\(downLoss)")
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
            }

            GeometryReader { proxy in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(colorScheme == .dark ? 0.10 : 0.07))
                    Capsule()
                        .fill(tint)
                        .frame(width: max(4, proxy.size.width * healthRatio))
                }
            }
            .frame(height: 4)
            .accessibilityHidden(true)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            TsubasaXPalette.tileSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
        )
        .accessibilityElement(children: .combine)
        .accessibilityLabel("路径 \(path.id)，\(stateTitle)，延迟 \(rttText)，上行丢包 \(upLoss)，下行丢包 \(downLoss)")
    }

    private var hopsSection: some View {
        VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            Text("中继逐跳指标")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            VStack(spacing: 6) {
                ForEach(details.hops, id: \.hop) { hop in
                    hopRow(hop)
                }
            }
        }
    }

    private func hopRow(_ hop: TsubasaHopTelemetry) -> some View {
        let rttText = TsubasaTelemetryFormatter.rtt(hop.minRTTMS)
        let lossText = TsubasaTelemetryFormatter.percent(hop.lossRate)
        let bwText = TsubasaTelemetryFormatter.bandwidth(hop.btlBwMbps > 0 ? hop.btlBwMbps : nil)
        let windowSuffix = hop.sizeWindow.map { " · 窗 \(TsubasaTelemetryFormatter.sizeWindow($0))" } ?? ""

        return HStack(spacing: TsubasaXSpacing.sm) {
            TsubasaXCapabilityBadge("第 \(hop.hop + 1) 跳", tint: TsubasaXPalette.brand(for: colorScheme))
            Spacer(minLength: 4)
            Text("\(rttText) · 丢包 \(lossText) · \(bwText)\(windowSuffix)")
                .font(.caption2.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                .minimumScaleFactor(0.75)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            TsubasaXPalette.tileSurface(for: colorScheme),
            in: RoundedRectangle(cornerRadius: TsubasaXRadius.sm, style: .continuous)
        )
        .accessibilityElement(children: .combine)
    }

    private var lookCutSitesSection: some View {
        let joinedSites = details.lookCutSites.joined(separator: ", ")
        return VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            HStack {
                Text("已规避拦截站点")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                TsubasaXCapabilityBadge(
                    "\(details.lookCutSites.count)",
                    tint: TsubasaXPalette.warning(for: colorScheme)
                )
            }
            Text(joinedSites)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("已规避拦截站点，共 \(details.lookCutSites.count) 个，\(joinedSites)")
    }

    private var scorecardDisclosure: some View {
        DisclosureGroup("评分卡原文", isExpanded: $isScorecardExpanded) {
            Text(details.scorecard)
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)
                .textSelection(.enabled)
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.top, 4)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
    }

    private func pathTint(_ state: TsubasaPathState) -> Color {
        switch state {
        case .active:
            return TsubasaXPalette.connected(for: colorScheme)
        case .standby:
            return .secondary
        case .dead:
            return TsubasaXPalette.danger(for: colorScheme)
        }
    }

    private func pathHealthRatio(_ path: TsubasaPathTelemetry) -> Double {
        switch path.state {
        case .dead:
            return 0.08
        case .standby:
            return 0.35
        case .active:
            let maxLoss = max(path.knownOutboundLoss ?? 0, path.knownInboundLoss ?? 0)
            let lossPenalty = min(0.65, maxLoss * 4.5)
            let pressedPenalty = path.pressed == true ? 0.15 : 0.0
            return max(0.20, 1.0 - lossPenalty - pressedPenalty)
        }
    }
}

enum LinkScoreTier {
    case excellent
    case good
    case fair
    case restricted

    static func classify(_ score: Int) -> LinkScoreTier {
        if score >= 85 { return .excellent }
        if score >= 70 { return .good }
        if score >= 50 { return .fair }
        return .restricted
    }

    var title: String {
        switch self {
        case .excellent:
            return "优秀"
        case .good:
            return "良好"
        case .fair:
            return "波动"
        case .restricted:
            return "受限"
        }
    }

    var symbol: String {
        switch self {
        case .excellent:
            return "checkmark.seal.fill"
        case .good:
            return "checkmark.circle.fill"
        case .fair:
            return "exclamationmark.triangle.fill"
        case .restricted:
            return "exclamationmark.octagon.fill"
        }
    }

    func tint(for colorScheme: ColorScheme) -> Color {
        switch self {
        case .excellent:
            return TsubasaXPalette.connected(for: colorScheme)
        case .good:
            return TsubasaXPalette.brand(for: colorScheme)
        case .fair:
            return TsubasaXPalette.warning(for: colorScheme)
        case .restricted:
            return TsubasaXPalette.danger(for: colorScheme)
        }
    }
}

public struct TsubasaXScoreRing: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private let score: Int
    private let tint: Color
    private let size: CGFloat

    public init(score: Int, tint: Color, size: CGFloat = 52) {
        self.score = score
        self.tint = tint
        self.size = size
    }

    public var body: some View {
        let clampedScore = min(max(score, 0), 100)
        let fraction = Double(clampedScore) / 100.0
        let lineWidth = max(4.0, size * 0.105)

        ZStack {
            Circle()
                .stroke(
                    Color.primary.opacity(colorScheme == .dark ? 0.12 : 0.08),
                    lineWidth: lineWidth
                )

            Circle()
                .trim(from: 0, to: fraction)
                .stroke(
                    AngularGradient(
                        colors: [tint.opacity(0.68), tint],
                        center: .center,
                        startAngle: .degrees(0),
                        endAngle: .degrees(360 * max(0.05, fraction))
                    ),
                    style: StrokeStyle(lineWidth: lineWidth, lineCap: .round)
                )
                .rotationEffect(.degrees(-90))
                .animation(
                    reduceMotion ? .easeInOut(duration: 0.18) : .spring(duration: 0.45, bounce: 0),
                    value: fraction
                )

            VStack(spacing: -2) {
                Text("\(clampedScore)")
                    .font(.system(size: size * 0.31, weight: .bold).monospacedDigit())
                    .foregroundStyle(.primary)
                    .contentTransition(.numericText())
                Text("/100")
                    .font(.system(size: max(8, size * 0.16), weight: .medium).monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        .frame(width: size, height: size)
        .accessibilityHidden(true)
    }
}
