import Foundation

public struct HandshakeAck: Codable, Sendable, Equatable {
    public let helperVersion: String
    public let protocolVersion: UInt16
    public let platform: String
    public let capabilities: [String]

    enum CodingKeys: String, CodingKey {
        case helperVersion = "helper_version"
        case protocolVersion = "protocol_version"
        case platform
        case capabilities
    }
}

public struct HelperStatus: Codable, Sendable, Equatable {
    public let helperVersion: String
    public let helperPID: UInt32
    public let uptimeSecs: UInt64
    public let coreState: IPCCoreState
    public let corePID: UInt32?
    public let activeConfigPath: String?
    public let inboundMode: IPCInboundMode
    public let outboundMode: IPCOutboundMode
    public let networkSnapshotPresent: Bool
    public let lastError: String?
    public let resolvedMixedAddr: String?
    public let controlAPIAddr: String?
    public let lastRecoverySummary: String?

    enum CodingKeys: String, CodingKey {
        case helperVersion = "helper_version"
        case helperPID = "helper_pid"
        case uptimeSecs = "uptime_secs"
        case coreState = "core_state"
        case corePID = "core_pid"
        case activeConfigPath = "active_config_path"
        case inboundMode = "inbound_mode"
        case outboundMode = "outbound_mode"
        case networkSnapshotPresent = "network_snapshot_present"
        case lastError = "last_error"
        case resolvedMixedAddr = "resolved_mixed_addr"
        case controlAPIAddr = "control_api_addr"
        case lastRecoverySummary = "last_recovery_summary"
    }
}

public struct CoreLifecycleAck: Codable, Sendable, Equatable {
    public let state: IPCCoreState
    public let corePID: UInt32?
    public let startedAtMS: UInt64?

    enum CodingKeys: String, CodingKey {
        case state
        case corePID = "core_pid"
        case startedAtMS = "started_at_ms"
    }
}

public struct ModeState: Codable, Sendable, Equatable {
    public let inboundMode: IPCInboundMode
    public let outboundMode: IPCOutboundMode

    enum CodingKeys: String, CodingKey {
        case inboundMode = "inbound_mode"
        case outboundMode = "outbound_mode"
    }
}

public struct NetworkSnapshotInfo: Codable, Sendable, Equatable {
    public let snapshotID: String
    public let capturedAtMS: UInt64
    public let hasSystemProxy: Bool
    public let hasDNS: Bool
    public let hasRoutes: Bool

    enum CodingKeys: String, CodingKey {
        case snapshotID = "snapshot_id"
        case capturedAtMS = "captured_at_ms"
        case hasSystemProxy = "has_system_proxy"
        case hasDNS = "has_dns"
        case hasRoutes = "has_routes"
    }
}

public enum IPCRecoveryItem: String, Codable, Sendable, Equatable {
    case systemProxy = "system_proxy"
    case dns
    case routes
    case firewall
    case tunInterface = "tun_interface"
}

public struct RecoveryReport: Codable, Sendable, Equatable {
    public let recovered: Bool
    public let restoredItems: [IPCRecoveryItem]
    public let warnings: [String]

    enum CodingKeys: String, CodingKey {
        case recovered
        case restoredItems = "restored_items"
        case warnings
    }
}

public struct ControlAPICredentials: Codable, Sendable, Equatable {
    public let addr: String
    public let bearerToken: String

    public init(addr: String, bearerToken: String) {
        self.addr = addr
        self.bearerToken = bearerToken
    }

    enum CodingKeys: String, CodingKey {
        case addr
        case bearerToken = "bearer_token"
    }
}

private struct IPCPongValue: Decodable {
    let serverTimeMS: UInt64

    enum CodingKeys: String, CodingKey {
        case serverTimeMS = "server_time_ms"
    }
}

public enum IPCResponse: Decodable, Sendable, Equatable {
    case handshakeAck(HandshakeAck)
    case pong(serverTimeMS: UInt64)
    case status(HelperStatus)
    case coreLifecycle(CoreLifecycleAck)
    case modeState(ModeState)
    case networkSnapshot(NetworkSnapshotInfo)
    case recovery(RecoveryReport)
    case controlAPICredentials(ControlAPICredentials)

    private enum CodingKeys: String, CodingKey {
        case type
        case value
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .type)
        switch kind {
        case "handshake_ack":
            self = try .handshakeAck(container.decode(HandshakeAck.self, forKey: .value))
        case "pong":
            let pong = try container.decode(IPCPongValue.self, forKey: .value)
            self = .pong(serverTimeMS: pong.serverTimeMS)
        case "status":
            self = try .status(container.decode(HelperStatus.self, forKey: .value))
        case "core_lifecycle":
            self = try .coreLifecycle(container.decode(CoreLifecycleAck.self, forKey: .value))
        case "mode_state":
            self = try .modeState(container.decode(ModeState.self, forKey: .value))
        case "network_snapshot":
            self = try .networkSnapshot(container.decode(NetworkSnapshotInfo.self, forKey: .value))
        case "recovery":
            self = try .recovery(container.decode(RecoveryReport.self, forKey: .value))
        case "control_api_credentials":
            self = try .controlAPICredentials(container.decode(ControlAPICredentials.self, forKey: .value))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown IPC response type: \(kind)"
            )
        }
    }
}

public enum IPCResponseResult: Decodable, Sendable, Equatable {
    case ok(IPCResponse)
    case err(IPCProtocolError)

    private enum CodingKeys: String, CodingKey {
        case status
        case data
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let status = try container.decode(String.self, forKey: .status)
        switch status {
        case "ok":
            self = try .ok(container.decode(IPCResponse.self, forKey: .data))
        case "err":
            self = try .err(container.decode(IPCProtocolError.self, forKey: .data))
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .status,
                in: container,
                debugDescription: "Unknown IPC response status: \(status)"
            )
        }
    }
}

public struct IPCResponseEnvelope: Decodable, Sendable, Equatable {
    public let version: UInt16
    public let id: UInt64
    public let result: IPCResponseResult
}

public enum TsubasaXIPCFramerError: LocalizedError, Equatable {
    case emptyFrame
    case frameTooLarge(Int)
    case truncatedHeader
    case truncatedPayload

    public var errorDescription: String? {
        switch self {
        case .emptyFrame:
            return "IPC 帧长度为空"
        case let .frameTooLarge(size):
            return "IPC 帧长度超出上限（\(size) 字节）"
        case .truncatedHeader:
            return "IPC 帧头不完整"
        case .truncatedPayload:
            return "IPC 帧载荷不完整"
        }
    }
}

public enum TsubasaXIPCFramer {
    public static func encodeFrame(
        _ payload: Data,
        maxLength: Int = TsubasaXIPCConstants.maxFrameLength
    ) throws -> Data {
        guard !payload.isEmpty else {
            throw TsubasaXIPCFramerError.emptyFrame
        }
        guard payload.count <= maxLength else {
            throw TsubasaXIPCFramerError.frameTooLarge(payload.count)
        }
        var lengthBE = UInt32(payload.count).bigEndian
        var framed = Data(capacity: TsubasaXIPCConstants.frameHeaderLength + payload.count)
        withUnsafeBytes(of: &lengthBE) { framed.append(contentsOf: $0) }
        framed.append(payload)
        return framed
    }

    public static func decodeLengthHeader(
        _ header: Data,
        maxLength: Int = TsubasaXIPCConstants.maxFrameLength
    ) throws -> Int {
        guard header.count == TsubasaXIPCConstants.frameHeaderLength else {
            throw TsubasaXIPCFramerError.truncatedHeader
        }
        let b0 = UInt32(header[header.startIndex]) << 24
        let b1 = UInt32(header[header.startIndex + 1]) << 16
        let b2 = UInt32(header[header.startIndex + 2]) << 8
        let b3 = UInt32(header[header.startIndex + 3])
        let length = Int(b0 | b1 | b2 | b3)
        guard length > 0 else {
            throw TsubasaXIPCFramerError.emptyFrame
        }
        guard length <= maxLength else {
            throw TsubasaXIPCFramerError.frameTooLarge(length)
        }
        return length
    }
}
