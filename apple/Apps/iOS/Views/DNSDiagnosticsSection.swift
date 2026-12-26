import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

struct DNSDiagnosticsSection: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let searchText: String

    @State private var queryHost = ""
    @State private var queryPort = "443"
    @State private var queryNetwork = "tcp"
    @State private var isTrying = false
    @State private var tryResult: RuleTryResult?
    @State private var tryError: String?

    var body: some View {
        ruleTrySection
        dnsDecisionsListSection
    }

    private var ruleTrySection: some View {
        Section("域名规则试算") {
            HStack(spacing: TsubasaXSpacing.sm) {
                TextField("输入域名或 IP（如 openai.com）", text: $queryHost)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .submitLabel(.search)
                    .onSubmit { Task { await runRuleTry() } }

                Button {
                    Task { await runRuleTry() }
                } label: {
                    if isTrying {
                        ProgressView()
                            .controlSize(.small)
                    } else {
                        Text("试算")
                            .fontWeight(.semibold)
                    }
                }
                .buttonStyle(.borderedProminent)
                .tint(TsubasaXPalette.prominentBrandFill(for: colorScheme))
                .disabled(!appState.isTunnelActive || isTrying || trimmedQueryHost.isEmpty)
            }

            HStack(spacing: TsubasaXSpacing.md) {
                Picker("协议", selection: $queryNetwork) {
                    Text("TCP").tag("tcp")
                    Text("UDP").tag("udp")
                }
                .pickerStyle(.segmented)
                .frame(maxWidth: 140)

                TextField("端口", text: $queryPort)
                    .keyboardType(.numberPad)
                    .multilineTextAlignment(.trailing)
                    .font(.subheadline.monospacedDigit())
            }

            if !appState.isTunnelActive {
                Text("开启隧道后可实时试算路由规则、策略链与 DNS 分流。")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }

            if let tryError {
                TsubasaXInlineNoticeRow(style: .error, message: tryError)
            }

            if let result = tryResult {
                ruleTryResultCard(result)
            }
        }
    }

    @ViewBuilder
    private func ruleTryResultCard(_ result: RuleTryResult) -> some View {
        let targetHost = result.domain.isEmpty ? result.ip : result.domain
        let resolvedLabel: String = if result.action.lowercased() == "reject" {
            "拦截"
        } else if !result.resolvedOutbound.isEmpty {
            OutboundDisplayName.displayName(for: result.resolvedOutbound)
        } else if !result.outbound.isEmpty {
            OutboundDisplayName.displayName(for: result.outbound)
        } else {
            "—"
        }

        VStack(alignment: .leading, spacing: TsubasaXSpacing.xs) {
            HStack {
                Text(result.matched ? "命中规则" : "走默认兜底")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(
                        result.action.lowercased() == "reject"
                            ? TsubasaXPalette.danger(for: colorScheme)
                            : TsubasaXPalette.brand(for: colorScheme)
                    )
                Spacer()
                Text(resolvedLabel)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            Text("规则：\(result.rule.isEmpty ? "final" : result.rule)")
                .font(.caption2.monospaced())
                .foregroundStyle(.secondary)

            if !result.chain.isEmpty {
                let chainText = result.chain.map(OutboundDisplayName.displayName(for:)).joined(separator: " › ")
                Text("策略链：\(chainText)")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            if !result.dnsServer.isEmpty {
                let dnsRuleSuffix = result.dnsRule.isEmpty ? "" : "（\(result.dnsRule)）"
                Text("DNS：\(result.dnsServer)\(dnsRuleSuffix)")
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
            }

            if !targetHost.isEmpty {
                HStack(spacing: TsubasaXSpacing.sm) {
                    quickOverrideButton(title: "设为代理", host: targetHost, outbound: TsubasaXConstants.groupDefault)
                    quickOverrideButton(title: "设为直连", host: targetHost, outbound: TsubasaXConstants.outboundDirect)
                    quickOverrideButton(
                        title: "设为拦截",
                        host: targetHost,
                        outbound: TsubasaXConstants.outboundBlock,
                        reject: true
                    )
                }
                .padding(.top, 4)
            }
        }
        .padding(.vertical, 4)
    }

    private func quickOverrideButton(
        title: String,
        host: String,
        outbound: String,
        reject: Bool = false
    ) -> some View {
        Button(title) {
            appState.addQuickDomainRule(host: host, outbound: outbound, reject: reject)
        }
        .font(.caption2.weight(.medium))
        .buttonStyle(.bordered)
        .controlSize(.small)
    }

    private var dnsDecisionsListSection: some View {
        let items = filteredDecisions
        let snapshot = appState.telemetry.dnsDecisions

        return Section {
            if !appState.isTunnelActive {
                ContentUnavailableView("未连接", systemImage: "network.slash")
            } else if items.isEmpty {
                ContentUnavailableView("暂无近期 DNS 决策", systemImage: "magnifyingglass.circle")
            } else {
                ForEach(items) { item in
                    DNSDecisionRowView(record: item)
                }
            }
        } header: {
            HStack {
                Text("近期 DNS 决策 · \(items.count)")
                Spacer()
                if snapshot.capacity > 0 {
                    Text("缓冲 \(snapshot.count)/\(snapshot.capacity)")
                        .font(.caption2.monospacedDigit())
                }
            }
        }
    }

    private var trimmedQueryHost: String {
        queryHost.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var filteredDecisions: [DNSDecisionRecord] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let list = appState.telemetry.dnsDecisions.decisions
        guard !needle.isEmpty else { return list }
        return list.filter { record in
            record.domain.localizedCaseInsensitiveContains(needle)
                || record.server.localizedCaseInsensitiveContains(needle)
                || record.matchedRule.localizedCaseInsensitiveContains(needle)
                || record.outbound.localizedCaseInsensitiveContains(needle)
                || record.resolvedOutbound.localizedCaseInsensitiveContains(needle)
                || record.answers.contains { $0.localizedCaseInsensitiveContains(needle) }
        }
    }

    private func runRuleTry() async {
        let target = trimmedQueryHost
        guard !target.isEmpty else { return }
        isTrying = true
        tryError = nil
        defer { isTrying = false }

        let parsedPort = Int32(queryPort.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 443
        let isIP = IPv4CIDR.isIPv4Literal(target) || IPv4CIDR.isIPv6Literal(target)
        do {
            tryResult = try await appState.tryRule(
                domain: isIP ? "" : target,
                ip: isIP ? target : "",
                network: queryNetwork,
                port: parsedPort > 0 && parsedPort <= 65535 ? parsedPort : 443
            )
        } catch {
            tryError = error.localizedDescription
        }
    }
}

private struct DNSDecisionRowView: View {
    @Environment(AppState.self) private var appState
    @Environment(\.colorScheme) private var colorScheme
    let record: DNSDecisionRecord

    var body: some View {
        let resolved = record.resolvedOutbound.isEmpty ? record.outbound : record.resolvedOutbound
        let answersText = record.answers.isEmpty ? record.rcode : record.answers.prefix(2).joined(separator: ", ")

        VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 6) {
                Text(record.domain.isEmpty ? "—" : record.domain)
                    .font(.subheadline.weight(.medium))
                    .lineLimit(1)
                    .truncationMode(.middle)
                Spacer(minLength: 4)
                if record.isFakeIP {
                    TsubasaXCapabilityBadge("FakeIP", tint: TsubasaXPalette.brand(for: colorScheme))
                } else if !record.queryType.isEmpty {
                    TsubasaXCapabilityBadge(record.queryType)
                }
            }

            HStack(spacing: 6) {
                Text(record.server.isEmpty ? record.serverType : record.server)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.secondary)
                if !resolved.isEmpty {
                    Text("› \(OutboundDisplayName.displayName(for: resolved))")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(TsubasaXPalette.brand(for: colorScheme))
                }
                Spacer(minLength: 4)
                if record.latencyMS > 0 {
                    Text(TsubasaTelemetryFormatter.rtt(record.latencyMS))
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.tertiary)
                }
            }

            if !answersText.isEmpty || !record.matchedRule.isEmpty {
                Text([answersText, record.matchedRule].filter { !$0.isEmpty }.joined(separator: " · "))
                    .font(.caption2.monospaced())
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }
        }
        .padding(.vertical, 2)
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            if !record.domain.isEmpty {
                Button("拦截", role: .destructive) {
                    appState.addQuickDomainRule(
                        host: record.domain,
                        outbound: TsubasaXConstants.outboundBlock,
                        reject: true
                    )
                }
                Button("直连") {
                    appState.addQuickDomainRule(
                        host: record.domain,
                        outbound: TsubasaXConstants.outboundDirect,
                        reject: false
                    )
                }
                .tint(TsubasaXPalette.connected(for: colorScheme))
                Button("代理") {
                    appState.addQuickDomainRule(
                        host: record.domain,
                        outbound: TsubasaXConstants.groupDefault,
                        reject: false
                    )
                }
                .tint(TsubasaXPalette.brand(for: colorScheme))
            }
        }
        .contextMenu {
            if !record.domain.isEmpty {
                Button("为该域名创建代理规则", systemImage: "arrow.up.right") {
                    appState.addQuickDomainRule(
                        host: record.domain,
                        outbound: TsubasaXConstants.groupDefault,
                        reject: false
                    )
                }
                Button("为该域名创建直连规则", systemImage: "arrow.forward") {
                    appState.addQuickDomainRule(
                        host: record.domain,
                        outbound: TsubasaXConstants.outboundDirect,
                        reject: false
                    )
                }
                Button("为该域名创建拦截规则", systemImage: "hand.raised.fill", role: .destructive) {
                    appState.addQuickDomainRule(
                        host: record.domain,
                        outbound: TsubasaXConstants.outboundBlock,
                        reject: true
                    )
                }
            }
        }
    }
}
