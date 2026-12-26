import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct MacRuleDiagnosticsView: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState
    let onPrefillRule: (RuleMatcherKind, String) -> Void

    @State private var targetInput = ""
    @State private var portInput = "443"
    @State private var networkInput = "tcp"
    @State private var processInput = ""
    @State private var tryResult: RuleTryResult?
    @State private var tryError: String?
    @State private var isTrying = false

    @State private var decisionsSnapshot = DNSDecisionsSnapshot()
    @State private var filterQuery = ""
    @State private var isLoadingDecisions = false
    @State private var decisionsError: String?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                ruleTryCard
                dnsDecisionsCard
            }
        }
        .task(id: appState.isActive) {
            if appState.isActive {
                await loadDecisions()
            } else {
                decisionsSnapshot = DNSDecisionsSnapshot()
                tryResult = nil
            }
        }
    }

    private var ruleTryCard: some View {
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("域名 / IP 规则试算")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                    Spacer()
                    Text("纯内存求值，不产生外网流量")
                        .font(.system(size: 11))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }

                HStack(spacing: 8) {
                    TextField("输入域名或 IP（如 openai.com 或 1.1.1.1）", text: $targetInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .onSubmit { Task { await runRuleTry() } }

                    TextField("端口", text: $portInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12, design: .monospaced))
                        .frame(width: 64)

                    Picker("", selection: $networkInput) {
                        Text("TCP").tag("tcp")
                        Text("UDP").tag("udp")
                    }
                    .labelsHidden()
                    .frame(width: 72)

                    TextField("进程名（可选）", text: $processInput)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 12))
                        .frame(width: 118)

                    Button(isTrying ? "试算中…" : "试算") {
                        Task { await runRuleTry() }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(!appState.isActive || isTrying)
                }

                if !appState.isActive {
                    Text("启动代理核心后可使用实时规则试算。")
                        .font(.system(size: 11.5))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                } else if let tryError {
                    TsubasaXInlineNoticeRow(style: .error, message: tryError)
                } else if let result = tryResult {
                    tryResultBanner(result)
                }
            }
        }
    }

    private func tryResultBanner(_ result: RuleTryResult) -> some View {
        let targetDomain = result.domain.isEmpty ? result.ip : result.domain
        let isDomain = !result.domain.isEmpty
        let isReject = result.action.lowercased() == "reject"
        let outboundDisplay: String = if isReject {
            "拒绝拦截"
        } else if !result.chain.isEmpty {
            result.chain.map(MacOutboundNaming.display).joined(separator: " › ")
        } else if !result.resolvedOutbound.isEmpty {
            MacOutboundNaming.display(result.resolvedOutbound)
        } else if !result.outbound.isEmpty {
            MacOutboundNaming.display(result.outbound)
        } else {
            "—"
        }

        return VStack(alignment: .leading, spacing: 10) {
            HStack(spacing: 16) {
                resultMetric("命中规则", result.matched ? "#\(result.ruleIndex) \(result.rule)" : "默认兜底 (final)")
                resultMetric("出口链路", outboundDisplay, tint: isReject ? MacPalette.danger(scheme) : nil)
                resultMetric("DNS 解析", result.dnsServer.isEmpty ? "—" : "\(result.dnsServer) (\(result.dnsAction))")
                resultMetric("运行模式", result.mode.isEmpty ? "—" : result.mode)
            }

            if !targetDomain.isEmpty {
                HStack(spacing: 8) {
                    Text("快速覆写：")
                        .font(.system(size: 11))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                    let kind: RuleMatcherKind = isDomain ? .domain : .ipCIDR
                    let pattern = isDomain
                        ? targetDomain
                        : (targetDomain.contains("/") ? targetDomain : (targetDomain.contains(":")
                                ? "\(targetDomain)/128"
                                : "\(targetDomain)/32"))
                    MacSmallButton(title: "走代理") {
                        Task {
                            await appState.addUserRule(
                                UserRule(kind: kind, pattern: pattern, outbound: TsubasaXConstants.groupDefault)
                            )
                        }
                    }
                    MacSmallButton(title: "走直连") {
                        Task {
                            await appState.addUserRule(
                                UserRule(kind: kind, pattern: pattern, outbound: TsubasaXConstants.outboundDirect)
                            )
                        }
                    }
                    MacSmallButton(title: "拦截") {
                        Task {
                            await appState.addUserRule(
                                UserRule(
                                    kind: kind,
                                    pattern: pattern,
                                    outbound: TsubasaXConstants.outboundBlock,
                                    reject: true
                                )
                            )
                        }
                    }
                    MacSmallButton(title: "自定义规则…") {
                        onPrefillRule(kind, pattern)
                    }
                    Spacer()
                }
            }
        }
        .padding(12)
        .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
    }

    private func resultMetric(_ title: String, _ value: String, tint: Color? = nil) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 10.5))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
            Text(value)
                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                .foregroundStyle(tint ?? MacPalette.primaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var dnsDecisionsCard: some View {
        MacCard(padding: 0, cornerRadius: 14) {
            VStack(spacing: 0) {
                HStack(spacing: 10) {
                    Text("近期 DNS 决策")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(MacPalette.primaryText(scheme))
                    Text("\(decisionsSnapshot.count)/\(decisionsSnapshot.capacity)")
                        .font(.system(size: 11.5).monospacedDigit())
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                    Spacer()
                    MacSearchPill(prompt: "过滤域名", text: $filterQuery, width: 150)
                        .onSubmit { Task { await loadDecisions() } }
                    MacSmallButton(title: "刷新", systemImage: "arrow.clockwise") {
                        Task { await loadDecisions() }
                    }
                    .disabled(!appState.isActive || isLoadingDecisions)
                    MacSmallButton(title: "清空", systemImage: "trash") {
                        Task { await clearDecisions() }
                    }
                    .disabled(!appState.isActive || decisionsSnapshot.decisions.isEmpty)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 12)

                Rectangle().fill(MacPalette.separator(scheme)).frame(height: 0.5)

                if !appState.isActive {
                    emptyRow("启动代理核心后显示近期 DNS 解析与分流决策记录。")
                } else if let decisionsError {
                    TsubasaXInlineNoticeRow(style: .error, message: decisionsError)
                        .padding(14)
                } else if decisionsSnapshot.decisions.isEmpty {
                    emptyRow("暂无 DNS 解析决策记录，可点击刷新重新拉取。")
                } else {
                    decisionsHeader
                    Rectangle().fill(MacPalette.separator(scheme)).frame(height: 0.5)
                    LazyVStack(spacing: 0) {
                        ForEach(Array(decisionsSnapshot.decisions.enumerated()), id: \.element.id) { idx, record in
                            decisionRow(record, isStriped: !idx.isMultiple(of: 2))
                        }
                    }
                }
            }
        }
    }

    private var decisionsHeader: some View {
        HStack(spacing: 10) {
            Text("域名").frame(maxWidth: .infinity, alignment: .leading)
            Text("类型").frame(width: 42, alignment: .leading)
            Text("DNS 服务器").frame(width: 96, alignment: .leading)
            Text("解析结果").frame(width: 136, alignment: .leading)
            Text("命中规则").frame(width: 120, alignment: .leading)
            Text("出口").frame(width: 96, alignment: .leading)
        }
        .font(.system(size: 10.5, weight: .semibold))
        .foregroundStyle(MacPalette.secondaryText(scheme))
        .padding(.horizontal, 16)
        .frame(height: 28)
    }

    private func decisionRow(_ record: DNSDecisionRecord, isStriped: Bool) -> some View {
        let answersText = record.answers.isEmpty
            ? record.rcode
            : record.answers.prefix(2).joined(separator: ", ")
        let outboundText = record.resolvedOutbound.isEmpty
            ? (record.outbound.isEmpty ? "—" : MacOutboundNaming.display(record.outbound))
            : MacOutboundNaming.display(record.resolvedOutbound)
        return HStack(spacing: 10) {
            Text(record.domain)
                .font(.system(size: 12, weight: .medium, design: .monospaced))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(maxWidth: .infinity, alignment: .leading)

            Text(record.queryType.isEmpty ? "—" : record.queryType)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .frame(width: 42, alignment: .leading)

            HStack(spacing: 4) {
                Text(record.server.isEmpty ? "—" : record.server)
                    .lineLimit(1)
                if record.isFakeIP {
                    Text("Fake")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(MacPalette.brand(scheme))
                        .padding(.horizontal, 4)
                        .padding(.vertical, 1)
                        .background(MacPalette.brand(scheme).opacity(0.12), in: Capsule())
                }
            }
            .font(.system(size: 11))
            .foregroundStyle(MacPalette.secondaryText(scheme))
            .frame(width: 96, alignment: .leading)

            Text(answersText.isEmpty ? "—" : answersText)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .lineLimit(1)
                .truncationMode(.tail)
                .frame(width: 136, alignment: .leading)

            Text(record.matchedRule.isEmpty ? "—" : record.matchedRule)
                .font(.system(size: 11, design: .monospaced))
                .foregroundStyle(MacPalette.tertiaryText(scheme))
                .lineLimit(1)
                .truncationMode(.middle)
                .frame(width: 120, alignment: .leading)

            Text(outboundText)
                .font(.system(size: 11.5, weight: .medium))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
                .frame(width: 96, alignment: .leading)
        }
        .padding(.horizontal, 16)
        .frame(height: 34)
        .background(isStriped ? MacPalette.zebraStripe(scheme) : .clear)
        .contentShape(Rectangle())
        .contextMenu {
            decisionContextMenu(for: record)
        }
    }

    @ViewBuilder
    private func decisionContextMenu(for record: DNSDecisionRecord) -> some View {
        Button("试算此域名") {
            targetInput = record.domain
            Task { await runRuleTry() }
        }
        Divider()
        Button("创建代理覆写规则") {
            Task {
                await appState.addUserRule(
                    UserRule(kind: .domain, pattern: record.domain, outbound: TsubasaXConstants.groupDefault)
                )
            }
        }
        Button("创建直连覆写规则") {
            Task {
                await appState.addUserRule(
                    UserRule(kind: .domain, pattern: record.domain, outbound: TsubasaXConstants.outboundDirect)
                )
            }
        }
        Button("自定义规则…") {
            onPrefillRule(.domain, record.domain)
        }
        Divider()
        Button("复制域名") {
            appState.copyText(record.domain, toastMessage: "已复制域名")
        }
    }

    private func emptyRow(_ text: String) -> some View {
        Text(text)
            .font(.system(size: 12))
            .foregroundStyle(MacPalette.secondaryText(scheme))
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func runRuleTry() async {
        guard let client = appState.controlClient, appState.isActive else { return }
        let trimmed = targetInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            tryError = "请输入要试算的域名或 IP"
            return
        }
        let port = Int(portInput.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 443
        let isIP = DesktopDNSInputValidator.isIPLiteral(trimmed)
        let proc = processInput.trimmingCharacters(in: .whitespacesAndNewlines)
        isTrying = true
        tryError = nil
        defer { isTrying = false }
        do {
            tryResult = try await client.tryRule(
                domain: isIP ? nil : trimmed,
                ip: isIP ? trimmed : nil,
                port: port,
                network: networkInput,
                process: proc.isEmpty ? nil : proc
            )
        } catch {
            tryResult = nil
            tryError = error.localizedDescription
        }
    }

    private func loadDecisions() async {
        guard let client = appState.controlClient, appState.isActive else { return }
        isLoadingDecisions = true
        decisionsError = nil
        defer { isLoadingDecisions = false }
        do {
            decisionsSnapshot = try await client.fetchDNSDecisions(limit: 120, query: filterQuery)
        } catch {
            decisionsError = error.localizedDescription
        }
    }

    private func clearDecisions() async {
        guard let client = appState.controlClient, appState.isActive else { return }
        do {
            try await client.clearDNSDecisions()
            decisionsSnapshot = DNSDecisionsSnapshot(
                capacity: decisionsSnapshot.capacity,
                count: 0,
                lowMemory: decisionsSnapshot.lowMemory,
                decisions: []
            )
            appState.showToast("已清空 DNS 决策记录", style: .info)
        } catch {
            decisionsError = error.localizedDescription
        }
    }
}
