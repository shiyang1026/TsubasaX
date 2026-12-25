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
            VStack(alignment: .leading, spacing: 16) {
                identityHeader(conn)
                HStack(spacing: 8) {
                    metric("下载", DesktopByteFormat.bytes(conn.download), MacPalette.downloadChart(scheme))
                    metric("上传", DesktopByteFormat.bytes(conn.upload), MacPalette.uploadChart(scheme))
                }
                decisionPath(conn)
                VStack(spacing: 8) {
                    kvRow("来源", "\(conn.metadata.sourceIP):\(conn.metadata.sourcePort)", mono: true)
                    kvRow("目标 IP", conn.metadata.destinationIP.isEmpty ? "—" : conn.metadata.destinationIP, mono: true)
                    kvRow("入站", conn.metadata.connType.isEmpty ? "—" : conn.metadata.connType, mono: true)
                    if !conn.metadata.sanitizedProcessPath.isEmpty {
                        kvRow("路径", appBundlePath(conn.metadata.sanitizedProcessPath), mono: false)
                    }
                }
                Spacer(minLength: 0)
                footerActions(conn)
            }
            .padding(16)
        } else {
            VStack(spacing: 6) {
                Image(systemName: "cursorarrow.click")
                    .font(.system(size: 18))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                Text("未选择连接")
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                Text("点选左侧连接行查看路由链路与详情")
                    .font(.system(size: 11))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .multilineTextAlignment(.center)
            }
            .padding(16)
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    private func identityHeader(_ conn: DesktopActiveConnection) -> some View {
        HStack(spacing: 10) {
            Image(nsImage: ProcessIconCache.shared.icon(forProcessPath: conn.metadata.sanitizedProcessPath))
                .resizable()
                .interpolation(.high)
                .frame(width: 34, height: 34)
                .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            VStack(alignment: .leading, spacing: 2) {
                Text(conn.displayHostOnly)
                    .font(.system(size: 13, weight: .semibold, design: .monospaced))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .textSelection(.enabled)
                HStack(spacing: 5) {
                    Circle()
                        .fill(MacPalette.connected(scheme))
                        .frame(width: 6, height: 6)
                    Text(statusLine(conn))
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                }
            }
        }
    }

    private func statusLine(_ conn: DesktopActiveConnection) -> String {
        let base = "\(conn.metadata.network.uppercased()) :\(conn.metadata.destinationPort)"
        guard let started = ClashTimestamp.parse(conn.start) else { return base }
        return "\(base) · \(DesktopElapsedFormat.compact(seconds: Int(Date().timeIntervalSince(started))))"
    }

    private func metric(_ label: String, _ value: String, _ tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            Text(label)
                .font(.system(size: 10.5, weight: .medium))
                .foregroundStyle(tint)
            Text(value)
                .font(.system(size: 13.5, weight: .semibold).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
    }

    private func decisionPath(_ conn: DesktopActiveConnection) -> some View {
        let rule = ruleStep(DesktopRuleMatch(rule: conn.rule, payload: conn.rulePayload))
        let node = conn.chains.first.map(MacOutboundNaming.display) ?? "直连"
        let group = conn.chains.count > 1 ? conn.chains.last ?? "" : ""
        let delay = appState.nodeDelays[conn.chains.first ?? ""].flatMap(\.self)
        let nodeDetail = [group.isEmpty ? "出站节点" : group, delay.map { "\($0) ms" }]
            .compactMap(\.self)
            .joined(separator: " · ")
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
            .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        }
    }

    private func ruleStep(_ match: DesktopRuleMatch) -> (title: String, detail: String) {
        switch match.kind {
        case .fallback: return ("默认回落", "兜底策略")
        case .ruleSet: return (match.value, "命中规则集")
        case let .matcher(key): return (match.value, "命中规则 · \(key)")
        }
    }

    private func step(_ title: String, _ detail: String, _ dot: Color, hasLine: Bool) -> some View {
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
            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(MacPalette.primaryText(scheme))
                    .lineLimit(1)
                Text(detail)
                    .font(.system(size: 10.5))
                    .foregroundStyle(MacPalette.tertiaryText(scheme))
                    .lineLimit(1)
            }
            .padding(.bottom, hasLine ? 7 : 0)
        }
    }

    private func kvRow(_ key: String, _ value: String, mono: Bool) -> some View {
        HStack(spacing: 8) {
            Text(key)
                .font(.system(size: 11.5))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .fixedSize()
            Spacer(minLength: 8)
            Text(value)
                .font(mono ? .system(size: 11.5, design: .monospaced) : .system(size: 11.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .textSelection(.enabled)
        }
    }

    private func appBundlePath(_ path: String) -> String {
        if let range = path.range(of: ".app/") {
            return String(path[..<range.upperBound].dropLast())
        }
        return path
    }

    private func footerActions(_ conn: DesktopActiveConnection) -> some View {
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
                .frame(height: 29)
                .background(MacPalette.subtleFill(scheme), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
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
                    .frame(height: 29)
                    .background(
                        MacPalette.danger(scheme).opacity(0.14),
                        in: RoundedRectangle(cornerRadius: 7, style: .continuous)
                    )
                    .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
            }
            .buttonStyle(MacPressableStyle())
        }
    }

    private func addRule(_ kind: RuleMatcherKind, _ pattern: String, _ outbound: String) {
        Task { await appState.addUserRule(UserRule(kind: kind, pattern: pattern, outbound: outbound)) }
    }
}
