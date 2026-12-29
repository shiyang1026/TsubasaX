import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct ConnectionInspectorPanel: View {
    @Environment(\.colorScheme) private var scheme
    let connection: DesktopActiveConnection?
    let appState: MacAppState

    var body: some View {
        if let conn = connection {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 14) {
                        identityHeader(conn)
                        trafficGrid(conn)
                        decisionPath(conn)
                        metadataSection(conn)
                    }
                    .padding(16)
                }
                .scrollIndicators(.automatic)

                Rectangle()
                    .fill(MacPalette.separator(scheme))
                    .frame(height: 0.5)

                footerActions(conn)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 12)
            }
        } else {
            MacEmptyStateView(
                symbol: "cursorarrow.click",
                title: "未选择连接",
                detail: "点选左侧连接行查看路由链路与详情"
            )
        }
    }

    private func identityHeader(_ conn: DesktopActiveConnection) -> some View {
        let targetEndpoint = ConnectionEndpointFormatter.displayTarget(for: conn)
        let proto = conn.metadata.network.isEmpty ? "TCP" : conn.metadata.network.uppercased()
        let port = MacPortDisplay.formatPort(conn.metadata.destinationPort)
        let elapsed = elapsedDuration(conn)

        return HStack(alignment: .top, spacing: 10) {
            Image(nsImage: ProcessIconCache.shared.icon(forProcessPath: conn.metadata.sanitizedProcessPath))
                .resizable()
                .interpolation(.high)
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 4) {
                    Text(verbatim: conn.displayHostOnly)
                        .font(.system(size: 13, weight: .semibold, design: .monospaced))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)
                    Spacer(minLength: 2)
                    MacSoftCopyButton(help: "复制目标主机") {
                        appState.copyText(targetEndpoint, toastMessage: "已复制目标主机")
                    }
                }

                HStack(spacing: 5) {
                    Circle()
                        .fill(MacPalette.connected(scheme))
                        .frame(width: 5.5, height: 5.5)
                    Text(verbatim: proto)
                        .font(.system(size: 10, weight: .semibold, design: .monospaced))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(
                            MacPalette.subtleFill(scheme),
                            in: RoundedRectangle(cornerRadius: 4, style: .continuous)
                        )
                    if !port.isEmpty {
                        Text(verbatim: ":\(port)")
                            .font(.system(size: 11, design: .monospaced))
                            .foregroundStyle(MacPalette.secondaryText(scheme))
                    }
                    if let elapsed {
                        Text(verbatim: "· \(elapsed)")
                            .font(.system(size: 11).monospacedDigit())
                            .foregroundStyle(MacPalette.tertiaryText(scheme))
                    }
                }
                .lineLimit(1)
            }
        }
    }

    private func elapsedDuration(_ conn: DesktopActiveConnection) -> String? {
        guard let started = ClashTimestamp.parse(conn.start) else { return nil }
        return DesktopElapsedFormat.compact(seconds: Int(Date().timeIntervalSince(started)))
    }

    private func trafficGrid(_ conn: DesktopActiveConnection) -> some View {
        Grid(alignment: .topLeading, horizontalSpacing: 8, verticalSpacing: 8) {
            GridRow {
                trafficTile(
                    label: "下载",
                    symbol: "arrow.down",
                    value: DesktopByteFormat.bytes(conn.download),
                    tint: MacPalette.downloadChart(scheme)
                )
                trafficTile(
                    label: "上传",
                    symbol: "arrow.up",
                    value: DesktopByteFormat.bytes(conn.upload),
                    tint: MacPalette.uploadChart(scheme)
                )
            }
        }
    }

    private func trafficTile(label: String, symbol: String, value: String, tint: Color) -> some View {
        let shape = RoundedRectangle(cornerRadius: 9, style: .continuous)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 3.5) {
                Image(systemName: symbol)
                    .font(.system(size: 9.5, weight: .bold))
                Text(label)
                    .font(.system(size: 10.5, weight: .semibold))
            }
            .foregroundStyle(tint)
            Text(verbatim: value)
                .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
                .contentTransition(.numericText())
                .lineLimit(1)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MacPalette.insetFill(scheme), in: shape)
        .overlay(shape.strokeBorder(MacPalette.separator(scheme).opacity(0.65), lineWidth: 0.5))
    }
}

private extension ConnectionInspectorPanel {
    func decisionPath(_ conn: DesktopActiveConnection) -> some View {
        let rule = ruleStep(DesktopRuleMatch(rule: conn.rule, payload: conn.rulePayload))
        let node = conn.chains.first.map(MacOutboundNaming.display) ?? "直连"
        let group = conn.chains.count > 1 ? conn.chains.last ?? "" : ""
        let delay = appState.nodeDelays[conn.chains.first ?? ""].flatMap(\.self)
        let delayLabel = delay.map { $0 > 0 ? "\(String($0)) ms" : "超时" }
        let nodeDetail = [group.isEmpty ? "出站节点" : group, delayLabel]
            .compactMap(\.self)
            .joined(separator: " · ")
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return VStack(alignment: .leading, spacing: 6) {
            Text("路由决策")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            VStack(alignment: .leading, spacing: 0) {
                step(conn.displayProcess, "本机进程", MacPalette.secondaryText(scheme), hasLine: true)
                step(rule.title, rule.detail, MacPalette.brand(scheme), hasLine: true)
                step(
                    node,
                    nodeDetail,
                    conn.isDirect ? MacPalette.tertiaryText(scheme) : MacPalette.connected(scheme),
                    hasLine: false
                )
            }
            .padding(11)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(MacPalette.insetFill(scheme), in: shape)
            .overlay(shape.strokeBorder(MacPalette.separator(scheme).opacity(0.65), lineWidth: 0.5))
        }
    }

    func ruleStep(_ match: DesktopRuleMatch) -> (title: String, detail: String) {
        switch match.kind {
        case .fallback: return ("默认回落", "兜底策略")
        case .ruleSet: return (match.value, "命中规则集")
        case let .matcher(key): return (match.value, "命中规则 · \(key)")
        }
    }

    func step(_ title: String, _ detail: String, _ dot: Color, hasLine: Bool) -> some View {
        HStack(alignment: .top, spacing: 9) {
            VStack(spacing: 0) {
                Circle()
                    .fill(dot)
                    .frame(width: 7, height: 7)
                    .padding(.top, 4)
                if hasLine {
                    Rectangle()
                        .fill(MacPalette.separator(scheme))
                        .frame(width: 1.2, height: 22)
                }
            }
            .frame(width: 8)
            VStack(alignment: .leading, spacing: 1.5) {
                Text(verbatim: title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .lineLimit(1)
                Text(verbatim: detail)
                    .font(.system(size: 10.5).monospacedDigit())
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                    .lineLimit(1)
            }
            .padding(.bottom, hasLine ? 7 : 0)
        }
    }

    func metadataSection(_ conn: DesktopActiveConnection) -> some View {
        let sourceEndpoint = MacPortDisplay.formatEndpoint(
            host: conn.metadata.sourceIP,
            port: conn.metadata.sourcePort
        )
        let destinationIP = conn.metadata.destinationIP.trimmingCharacters(in: .whitespacesAndNewlines)
        let inboundType = conn.metadata.connType.trimmingCharacters(in: .whitespacesAndNewlines)
        let processPath = conn.metadata.sanitizedProcessPath
        let shape = RoundedRectangle(cornerRadius: 10, style: .continuous)

        return VStack(alignment: .leading, spacing: 6) {
            Text("连接属性")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(MacPalette.tertiaryText(scheme))

            VStack(spacing: 0) {
                kvRow(
                    "来源",
                    value: sourceEndpoint,
                    mono: true,
                    copyValue: sourceEndpoint == "—" ? nil : sourceEndpoint,
                    copyToast: "已复制来源地址"
                )
                kvDivider
                kvRow(
                    "目标 IP",
                    value: destinationIP.isEmpty ? "—" : destinationIP,
                    mono: true,
                    copyValue: destinationIP.isEmpty ? nil : destinationIP,
                    copyToast: "已复制目标 IP"
                )
                kvDivider
                kvRow(
                    "入站",
                    value: inboundType.isEmpty ? "—" : inboundType,
                    mono: true,
                    copyValue: nil,
                    copyToast: ""
                )
                if !processPath.isEmpty {
                    kvDivider
                    kvRow(
                        "路径",
                        value: appBundlePath(processPath),
                        mono: false,
                        copyValue: processPath,
                        copyToast: "已复制进程路径"
                    )
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 4)
            .background(MacPalette.insetFill(scheme), in: shape)
            .overlay(shape.strokeBorder(MacPalette.separator(scheme).opacity(0.65), lineWidth: 0.5))
        }
    }

    var kvDivider: some View {
        Rectangle()
            .fill(MacPalette.separator(scheme).opacity(0.6))
            .frame(height: 0.5)
    }

    func kvRow(
        _ key: String,
        value: String,
        mono: Bool,
        copyValue: String?,
        copyToast: String
    ) -> some View {
        HStack(spacing: 6) {
            Text(key)
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .frame(width: 44, alignment: .leading)
            Spacer(minLength: 4)
            Text(verbatim: value)
                .font(mono ? .system(size: 11, design: .monospaced) : .system(size: 11))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
            if let copyValue {
                MacSoftCopyButton(help: "复制\(key)") {
                    appState.copyText(copyValue, toastMessage: copyToast)
                }
            }
        }
        .frame(height: 28)
    }

    func appBundlePath(_ path: String) -> String {
        if let range = path.range(of: ".app/") {
            return String(path[..<range.upperBound].dropLast())
        }
        return path
    }

    func footerActions(_ conn: DesktopActiveConnection) -> some View {
        HStack(spacing: 8) {
            Menu {
                if let target = ConnectionRuleTarget.forHost(of: conn) {
                    Button(target.proxyActionTitle) {
                        addRule(target.kind, target.pattern, TsubasaXConstants.groupDefault)
                    }
                    Button(target.directActionTitle) {
                        addRule(target.kind, target.pattern, TsubasaXConstants.outboundDirect)
                    }
                }
                if conn.displayProcess != "—" {
                    Button("进程走代理") { addRule(.processName, conn.displayProcess, TsubasaXConstants.groupDefault) }
                }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: "arrow.triangle.branch")
                        .font(.system(size: 11))
                    Text("创建规则")
                        .font(.system(size: 12, weight: .medium))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 9, weight: .semibold))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }
                .foregroundStyle(MacPalette.primaryText(scheme))
                .frame(maxWidth: .infinity)
                .frame(height: 30)
                .background(MacPalette.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 7, style: .continuous)
                        .strokeBorder(MacPalette.separator(scheme), lineWidth: 0.6)
                )
                .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)

            Button {
                Task { await appState.closeConnection(id: conn.id) }
            } label: {
                Text("断开")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MacPalette.danger(scheme))
                    .padding(.horizontal, 14)
                    .frame(height: 30)
                    .background(
                        MacPalette.danger(scheme).opacity(scheme == .dark ? 0.16 : 0.11),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .strokeBorder(MacPalette.danger(scheme).opacity(0.24), lineWidth: 0.6)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(MacPressableStyle())
        }
    }

    func addRule(_ kind: RuleMatcherKind, _ pattern: String, _ outbound: String) {
        Task { await appState.addUserRule(UserRule(kind: kind, pattern: pattern, outbound: outbound)) }
    }
}
