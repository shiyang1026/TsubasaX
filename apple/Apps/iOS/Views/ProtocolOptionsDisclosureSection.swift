import SwiftUI
import TsubasaXDesignSystem
import TsubasaXShared

enum OptionalBoolChoice: String, CaseIterable, Identifiable {
    case inherit
    case enabled
    case disabled

    var id: String {
        rawValue
    }

    init(_ value: Bool?) {
        switch value {
        case true:
            self = .enabled
        case false:
            self = .disabled
        case nil:
            self = .inherit
        }
    }

    var boolValue: Bool? {
        switch self {
        case .inherit:
            return nil
        case .enabled:
            return true
        case .disabled:
            return false
        }
    }

    func title(defaultLabel: String) -> String {
        switch self {
        case .inherit:
            return defaultLabel
        case .enabled:
            return "开启"
        case .disabled:
            return "关闭"
        }
    }
}

struct ProtocolOptionsDraft: Equatable {
    var pathsText = ""
    var hopText = ""
    var fec: OptionalBoolChoice = .inherit
    var fecMinRedundancyText = ""
    var fecResidualTargetText = ""
    var harq: OptionalBoolChoice = .inherit
    var udpOverStream: OptionalBoolChoice = .inherit
    var maxRateText = ""
    var connWindowText = ""
    var mtuText = ""
    var http3Downgrade: OptionalBoolChoice = .inherit
    var rests: OptionalBoolChoice = .inherit
    var fallbackTimeoutText = ""
    var noTailRepair: OptionalBoolChoice = .inherit
    var autotuneText = ""
    var alsoText = ""

    init(options: TsubasaProtocolOptions? = nil, also: [String] = []) {
        if let opt = options {
            pathsText = opt.paths.map(String.init) ?? ""
            hopText = opt.hop ?? ""
            fec = OptionalBoolChoice(opt.fec)
            fecMinRedundancyText = opt.fecMinRedundancy.map(String.init) ?? ""
            fecResidualTargetText = opt.fecResidualTarget.map { String($0) } ?? ""
            harq = OptionalBoolChoice(opt.harq)
            udpOverStream = OptionalBoolChoice(opt.udpOverStream)
            maxRateText = opt.maxRate ?? ""
            connWindowText = opt.connWindow.map(String.init) ?? ""
            mtuText = opt.mtu.map(String.init) ?? ""
            http3Downgrade = OptionalBoolChoice(opt.http3Downgrade)
            rests = OptionalBoolChoice(opt.rests)
            fallbackTimeoutText = opt.fallbackTimeout ?? ""
            noTailRepair = OptionalBoolChoice(opt.noTailRepair)
            autotuneText = opt.autotune ?? ""
        }
        alsoText = also.joined(separator: ", ")
    }

    var hasAnyOverride: Bool {
        !pathsText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !hopText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || fec != .inherit
            || !fecMinRedundancyText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !fecResidualTargetText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || harq != .inherit
            || udpOverStream != .inherit
            || !maxRateText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !connWindowText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !mtuText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || http3Downgrade != .inherit
            || rests != .inherit
            || !fallbackTimeoutText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || noTailRepair != .inherit
            || !autotuneText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            || !alsoText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
    }

    func parsedAlsoList(transport: String, hasVia: Bool) throws -> [String] {
        let items = alsoText
            .split(whereSeparator: { $0 == "," || $0 == "\n" })
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !items.isEmpty else { return [] }
        let normalizedTransport = transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard normalizedTransport == "udp" || normalizedTransport == "faketcp-auto" else {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3020,
                userInfo: [NSLocalizedDescriptionKey: "多入口 also 仅支持 UDP 或 faketcp-auto，请展开“高级协议参数”清空 also"]
            )
        }
        guard !hasVia else {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3021,
                userInfo: [NSLocalizedDescriptionKey: "多入口 also 不能与中继链 via 同时使用，请展开“高级协议参数”清空 also"]
            )
        }
        return items
    }

    func buildOptions(nodeContext: (look: String, hasVia: Bool)? = nil) throws -> TsubasaProtocolOptions? {
        let paths = try parsePositiveInt(pathsText, field: "多路径数 paths")
        let fecMin = try parsePositiveInt(fecMinRedundancyText, field: "FEC 最小冗余")
        let fecResidual = try parsePositiveDouble(fecResidualTargetText, field: "FEC 残余丢包目标")
        let connWindow = try parsePositiveUInt64(connWindowText, field: "流控窗口 conn_window")
        let mtu = try parsePositiveInt(mtuText, field: "载荷上限 MTU")

        if let nodeContext, rests == .enabled {
            let normalizedLook = nodeContext.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if normalizedLook != "quic" || nodeContext.hasVia {
                throw NSError(
                    domain: "io.github.shiyang1026.tsubasax",
                    code: 3022,
                    userInfo: [NSLocalizedDescriptionKey: "显式开启 QUIC 空闲休眠（rests）要求外层伪装为 QUIC 且未启用中继 via"]
                )
            }
        }

        let built = TsubasaProtocolOptions(
            paths: paths,
            hop: trimmedOrNil(hopText),
            fec: fec.boolValue,
            fecMinRedundancy: fecMin,
            fecResidualTarget: fecResidual,
            harq: harq.boolValue,
            udpOverStream: udpOverStream.boolValue,
            maxRate: trimmedOrNil(maxRateText),
            connWindow: connWindow,
            mtu: mtu,
            http3Downgrade: http3Downgrade.boolValue,
            rests: rests.boolValue,
            fallbackTimeout: trimmedOrNil(fallbackTimeoutText),
            noTailRepair: noTailRepair.boolValue,
            autotune: trimmedOrNil(autotuneText)
        )
        return built.normalized()
    }

    private func trimmedOrNil(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func parsePositiveInt(_ raw: String, field: String) throws -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Int(trimmed), value > 0 else {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3023,
                userInfo: [NSLocalizedDescriptionKey: "\(field) 必须为正整数"]
            )
        }
        return value
    }

    private func parsePositiveUInt64(_ raw: String, field: String) throws -> UInt64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = UInt64(trimmed), value > 0 else {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3024,
                userInfo: [NSLocalizedDescriptionKey: "\(field) 必须为正整数"]
            )
        }
        return value
    }

    private func parsePositiveDouble(_ raw: String, field: String) throws -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Double(trimmed), value.isFinite, value > 0, value < 1 else {
            throw NSError(
                domain: "io.github.shiyang1026.tsubasax",
                code: 3025,
                userInfo: [NSLocalizedDescriptionKey: "\(field) 必须为 (0, 1) 之间的小数"]
            )
        }
        return value
    }
}

struct ProtocolOptionsDisclosureSection: View {
    @Binding var draft: ProtocolOptionsDraft
    let isNodeLevel: Bool
    let isEditable: Bool
    @State private var isExpanded = false

    private var inheritLabel: String {
        isNodeLevel ? "跟随全局" : "核心默认"
    }

    var body: some View {
        Section {
            DisclosureGroup(isExpanded: $isExpanded) {
                pathsAndHopFields
                fecFields
                transportTuningFields
                if isNodeLevel {
                    TextField("多入口 IP（also，逗号分隔）", text: $draft.alsoText)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .disabled(!isEditable)
                }
                Text("iOS 低内存扩展会对并发路径与缓冲应用核心层安全限幅。")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            } label: {
                HStack(spacing: TsubasaXSpacing.sm) {
                    Text("高级协议参数")
                        .font(.subheadline.weight(.medium))
                    Spacer()
                    if draft.hasAnyOverride {
                        TsubasaXCapabilityBadge("已自定义")
                    }
                }
            }
        }
    }

    @ViewBuilder
    private var pathsAndHopFields: some View {
        TextField("多路径数 paths（留空默认，iOS 上限 4）", text: $draft.pathsText)
            .keyboardType(.numberPad)
            .disabled(!isEditable)
        TextField("端口轮换周期 hop（如 30s）", text: $draft.hopText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(!isEditable)
        TextField("回退超时 fallback_timeout（如 8s）", text: $draft.fallbackTimeoutText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(!isEditable)
    }

    @ViewBuilder
    private var fecFields: some View {
        triStatePicker("FEC 前向纠错", selection: $draft.fec)
        TextField("FEC 最小冗余 fec_min_redundancy", text: $draft.fecMinRedundancyText)
            .keyboardType(.numberPad)
            .disabled(!isEditable)
        TextField("FEC 残余目标（如 0.01）", text: $draft.fecResidualTargetText)
            .keyboardType(.decimalPad)
            .disabled(!isEditable)
        triStatePicker("HARQ 混合重传", selection: $draft.harq)
        Text("注：FEC 最小冗余、残余丢包目标、HARQ 及 fec_max_gen 等传统参数仅在与 <= v312 服务端互通时生效，v313+ 自动使用流式内联 FEC。")
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    @ViewBuilder
    private var transportTuningFields: some View {
        triStatePicker("UDP over Stream", selection: $draft.udpOverStream)
        Text("仅适用于服务端无法转发 UDP 的场景（需 v313+ 服务端）；开启后游戏与语音通话直连可能受限。")
            .font(.caption2)
            .foregroundStyle(.secondary)
        triStatePicker("HTTP/3 主动降级", selection: $draft.http3Downgrade)
        triStatePicker("QUIC 空闲休眠（rests）", selection: $draft.rests)
        TextField("上行码率上限 max_rate（如 30M / 0）", text: $draft.maxRateText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(!isEditable)
        TextField("流控窗口 conn_window（字节）", text: $draft.connWindowText)
            .keyboardType(.numberPad)
            .disabled(!isEditable)
        TextField("载荷上限 MTU（字节）", text: $draft.mtuText)
            .keyboardType(.numberPad)
            .disabled(!isEditable)
        triStatePicker("禁用尾包修复（no_tail_repair）", selection: $draft.noTailRepair)
        TextField("混淆自动调优周期（如 30m，留空关闭）", text: $draft.autotuneText)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .disabled(!isEditable)
        Text("注：no_tail_repair 与 autotune 仅在启用流量混淆且未开启外层伪装时生效。")
            .font(.caption2)
            .foregroundStyle(.secondary)
    }

    private func triStatePicker(_ title: String, selection: Binding<OptionalBoolChoice>) -> some View {
        Picker(title, selection: selection) {
            ForEach(OptionalBoolChoice.allCases) { option in
                Text(option.title(defaultLabel: inheritLabel)).tag(option)
            }
        }
        .disabled(!isEditable)
    }
}
