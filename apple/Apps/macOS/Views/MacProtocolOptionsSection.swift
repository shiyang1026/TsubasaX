import SwiftUI
import TsubasaXShared

enum ProtocolBoolOverride: String, CaseIterable, Identifiable {
    case inherit
    case enabled
    case disabled

    var id: String {
        rawValue
    }

    init(optionalBool: Bool?) {
        switch optionalBool {
        case nil: self = .inherit
        case true: self = .enabled
        case false: self = .disabled
        }
    }

    var optionalBool: Bool? {
        switch self {
        case .inherit: return nil
        case .enabled: return true
        case .disabled: return false
        }
    }

    var title: String {
        switch self {
        case .inherit: return "默认"
        case .enabled: return "开启"
        case .disabled: return "关闭"
        }
    }
}

enum ProtocolOptionsDraftError: LocalizedError {
    case invalidPositiveInt(field: String)
    case invalidPositiveFloat(field: String)
    case invalidPositiveUInt64(field: String)

    var errorDescription: String? {
        switch self {
        case let .invalidPositiveInt(field):
            return "\(field)需填写正整数，或留空沿用默认"
        case let .invalidPositiveFloat(field):
            return "\(field)需填写大于 0 的小数，或留空沿用默认"
        case let .invalidPositiveUInt64(field):
            return "\(field)需填写正整数字节数，或留空沿用默认"
        }
    }
}

struct ProtocolOptionsDraft: Equatable {
    var paths = ""
    var hop = ""
    var fec: ProtocolBoolOverride = .inherit
    var fecMinRedundancy = ""
    var fecResidualTarget = ""
    var harq: ProtocolBoolOverride = .inherit
    var udpOverStream: ProtocolBoolOverride = .inherit
    var maxRate = ""
    var connWindow = ""
    var mtu = ""
    var http3Downgrade: ProtocolBoolOverride = .inherit
    var rests: ProtocolBoolOverride = .inherit
    var fallbackTimeout = ""
    var noTailRepair: ProtocolBoolOverride = .inherit
    var autotune = ""

    init(options: TsubasaProtocolOptions? = nil) {
        guard let options else { return }
        paths = options.paths.map(String.init) ?? ""
        hop = options.hop ?? ""
        fec = ProtocolBoolOverride(optionalBool: options.fec)
        fecMinRedundancy = options.fecMinRedundancy.map(String.init) ?? ""
        fecResidualTarget = options.fecResidualTarget.map { String($0) } ?? ""
        harq = ProtocolBoolOverride(optionalBool: options.harq)
        udpOverStream = ProtocolBoolOverride(optionalBool: options.udpOverStream)
        maxRate = options.maxRate ?? ""
        connWindow = options.connWindow.map(String.init) ?? ""
        mtu = options.mtu.map(String.init) ?? ""
        http3Downgrade = ProtocolBoolOverride(optionalBool: options.http3Downgrade)
        rests = ProtocolBoolOverride(optionalBool: options.rests)
        fallbackTimeout = options.fallbackTimeout ?? ""
        noTailRepair = ProtocolBoolOverride(optionalBool: options.noTailRepair)
        autotune = options.autotune ?? ""
    }

    func buildOptions() throws -> TsubasaProtocolOptions? {
        let parsedPaths = try parseOptionalPositiveInt(paths, field: "多路径数")
        let parsedRedundancy = try parseOptionalPositiveInt(fecMinRedundancy, field: "FEC 最小冗余")
        let parsedResidual = try parseOptionalPositiveDouble(fecResidualTarget, field: "FEC 残余目标")
        let parsedWindow = try parseOptionalPositiveUInt64(connWindow, field: "连接流控窗口")
        let parsedMTU = try parseOptionalPositiveInt(mtu, field: "MTU")

        let opts = TsubasaProtocolOptions(
            paths: parsedPaths,
            hop: trimmedOrNil(hop),
            fec: fec.optionalBool,
            fecMinRedundancy: parsedRedundancy,
            fecResidualTarget: parsedResidual,
            harq: harq.optionalBool,
            udpOverStream: udpOverStream.optionalBool,
            maxRate: trimmedOrNil(maxRate),
            connWindow: parsedWindow,
            mtu: parsedMTU,
            http3Downgrade: http3Downgrade.optionalBool,
            rests: rests.optionalBool,
            fallbackTimeout: trimmedOrNil(fallbackTimeout),
            noTailRepair: noTailRepair.optionalBool,
            autotune: trimmedOrNil(autotune)
        )
        return opts.normalized()
    }

    private func trimmedOrNil(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func parseOptionalPositiveInt(_ raw: String, field: String) throws -> Int? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Int(trimmed), value > 0 else {
            throw ProtocolOptionsDraftError.invalidPositiveInt(field: field)
        }
        return value
    }

    private func parseOptionalPositiveDouble(_ raw: String, field: String) throws -> Double? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = Double(trimmed), value.isFinite, value > 0 else {
            throw ProtocolOptionsDraftError.invalidPositiveFloat(field: field)
        }
        return value
    }

    private func parseOptionalPositiveUInt64(_ raw: String, field: String) throws -> UInt64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        guard let value = UInt64(trimmed), value > 0 else {
            throw ProtocolOptionsDraftError.invalidPositiveUInt64(field: field)
        }
        return value
    }
}

struct MacProtocolOptionsFields: View {
    @Binding var draft: ProtocolOptionsDraft
    var alsoText: Binding<String>?
    var allowsAlso = false

    var body: some View {
        if let alsoText {
            TextField(
                "多入口地址（also）",
                text: alsoText,
                prompt: Text("可选，逗号分隔 IP 或 IP:端口")
            )
            .disabled(!allowsAlso)
        }

        TextField("多路径数（paths）", text: $draft.paths, prompt: Text("留空沿用默认"))
        TextField("端口轮换周期（hop）", text: $draft.hop, prompt: Text("如 30s"))
        boolPicker("前向纠错（FEC）", selection: $draft.fec)
        TextField("FEC 最小冗余包", text: $draft.fecMinRedundancy, prompt: Text("正整数"))
        TextField("FEC 残余丢包目标", text: $draft.fecResidualTarget, prompt: Text("如 0.001"))
        boolPicker("混合自动重传（HARQ）", selection: $draft.harq)
        Text("注：FEC 最小冗余、残余丢包目标、HARQ 及 fec_max_gen 等传统参数仅在与 <= v312 服务端互通时生效，v313+ 自动使用流式内联 FEC。")
            .font(.caption)
            .foregroundStyle(.secondary)
        boolPicker("UDP over Stream", selection: $draft.udpOverStream)
        Text("仅适用于服务端无法转发 UDP 的场景（需 v313+ 服务端）；开启后游戏与语音通话直连可能受限。")
            .font(.caption)
            .foregroundStyle(.secondary)
        TextField("上行码率上限（max_rate）", text: $draft.maxRate, prompt: Text("如 30M / 1.5G / none"))
        TextField("流控窗口（conn_window）", text: $draft.connWindow, prompt: Text("字节数"))
        TextField("传输 MTU", text: $draft.mtu, prompt: Text("留空自动探测"))
        boolPicker("HTTP/3 主动降级", selection: $draft.http3Downgrade)
        boolPicker("QUIC 空闲休眠（rests）", selection: $draft.rests)
        TextField("回退超时（fallback_timeout）", text: $draft.fallbackTimeout, prompt: Text("如 8s"))
        boolPicker("禁用尾包修复（no_tail_repair）", selection: $draft.noTailRepair)
        TextField("混淆自动调优周期（autotune）", text: $draft.autotune, prompt: Text("如 30m，留空关闭"))
        Text("注：no_tail_repair 与 autotune 仅在启用流量混淆且未开启外层伪装时生效。")
            .font(.caption)
            .foregroundStyle(.secondary)
    }

    private func boolPicker(_ title: String, selection: Binding<ProtocolBoolOverride>) -> some View {
        Picker(title, selection: selection) {
            ForEach(ProtocolBoolOverride.allCases) { option in
                Text(option.title).tag(option)
            }
        }
    }
}
