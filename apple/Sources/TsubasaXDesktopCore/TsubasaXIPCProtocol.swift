import Foundation
import TsubasaXShared

public enum TsubasaXIPCConstants {
    public static let protocolVersion: UInt16 = 1
    public static let frameHeaderLength = 4
    public static let maxFrameLength = 1024 * 1024
    public static let maxUnixSocketPathBytes = 103
    public static let macOSDaemonSocketPath = "/var/run/tsubasax/tsubasax-helper.sock"
    public static let defaultGracefulStopMS: UInt64 = 5000
}

public enum IPCErrorCode: String, Codable, Sendable, Equatable {
    case unsupportedVersion = "unsupported_version"
    case invalidRequest = "invalid_request"
    case unauthorized
    case invalidState = "invalid_state"
    case notFound = "not_found"
    case timeout
    case `internal`
}

public struct IPCProtocolError: Codable, Sendable, Equatable, LocalizedError {
    public let code: IPCErrorCode
    public let message: String
    public let retryable: Bool

    public init(code: IPCErrorCode, message: String, retryable: Bool) {
        self.code = code
        self.message = message
        self.retryable = retryable
    }

    public var errorDescription: String? {
        message
    }

    public var isAdminPrivilegeRequired: Bool {
        code == .unauthorized
    }
}

public enum IPCCoreState: String, Codable, Sendable, Equatable {
    case stopped
    case starting
    case running
    case stopping
    case failed
}

public enum IPCOutboundMode: String, Codable, Sendable, Equatable {
    case rule
    case global
    case direct

    public init(outboundMode: OutboundMode) {
        switch outboundMode {
        case .rule: self = .rule
        case .global: self = .global
        case .direct: self = .direct
        }
    }

    public var sharedMode: OutboundMode {
        switch self {
        case .rule: return .rule
        case .global: return .global
        case .direct: return .direct
        }
    }
}

public enum IPCInboundMode: Codable, Sendable, Equatable {
    case off
    case systemProxy(listenAddr: String, bypassList: [String])
    case tun(interfaceName: String, mtu: UInt16, strictRoute: Bool, ipv6: Bool)

    private enum CodingKeys: String, CodingKey {
        case type
        case listenAddr = "listen_addr"
        case bypassList = "bypass_list"
        case interfaceName = "interface_name"
        case mtu
        case strictRoute = "strict_route"
        case ipv6
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        let kind = try container.decode(String.self, forKey: .type)
        switch kind {
        case "off":
            self = .off
        case "system_proxy":
            let listenAddr = try container.decode(String.self, forKey: .listenAddr)
            let bypassList = try container.decode([String].self, forKey: .bypassList)
            self = .systemProxy(listenAddr: listenAddr, bypassList: bypassList)
        case "tun":
            let interfaceName = try container.decode(String.self, forKey: .interfaceName)
            let mtu = try container.decode(UInt16.self, forKey: .mtu)
            let strictRoute = try container.decode(Bool.self, forKey: .strictRoute)
            let ipv6 = try container.decode(Bool.self, forKey: .ipv6)
            self = .tun(interfaceName: interfaceName, mtu: mtu, strictRoute: strictRoute, ipv6: ipv6)
        default:
            throw DecodingError.dataCorruptedError(
                forKey: .type,
                in: container,
                debugDescription: "Unknown inbound mode type: \(kind)"
            )
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .off:
            try container.encode("off", forKey: .type)
        case let .systemProxy(listenAddr, bypassList):
            try container.encode("system_proxy", forKey: .type)
            try container.encode(listenAddr, forKey: .listenAddr)
            try container.encode(bypassList, forKey: .bypassList)
        case let .tun(interfaceName, mtu, strictRoute, ipv6):
            try container.encode("tun", forKey: .type)
            try container.encode(interfaceName, forKey: .interfaceName)
            try container.encode(mtu, forKey: .mtu)
            try container.encode(strictRoute, forKey: .strictRoute)
            try container.encode(ipv6, forKey: .ipv6)
        }
    }

    public var desktopMode: DesktopInboundMode {
        switch self {
        case .off: return .off
        case .systemProxy: return .systemProxy
        case .tun: return .tun
        }
    }
}

public enum IPCRequest: Encodable, Sendable, Equatable {
    case handshake(clientName: String, clientVersion: String)
    case ping
    case getStatus
    case startCore(
        configPath: String,
        workingDir: String?,
        tempDir: String?,
        inboundMode: IPCInboundMode,
        outboundMode: IPCOutboundMode
    )
    case stopCore(gracefulTimeoutMS: UInt64)
    case restartCore(
        configPath: String,
        workingDir: String?,
        tempDir: String?,
        gracefulTimeoutMS: UInt64
    )
    case reloadConfig(configPath: String)
    case setInboundMode(mode: IPCInboundMode)
    case setOutboundMode(mode: IPCOutboundMode)
    case captureNetworkSnapshot
    case recoverNetwork(force: Bool)
    case getControlAPICredentials

    private enum CodingKeys: String, CodingKey {
        case method
        case params
    }

    public var isIdempotentRead: Bool {
        switch self {
        case .ping, .getStatus, .getControlAPICredentials:
            return true
        case .handshake, .startCore, .stopCore, .restartCore, .reloadConfig,
             .setInboundMode, .setOutboundMode, .captureNetworkSnapshot, .recoverNetwork:
            return false
        }
    }

    public var isSafeToRetryOnDisconnect: Bool {
        switch self {
        case .ping, .getStatus, .getControlAPICredentials, .stopCore:
            return true
        case .handshake, .startCore, .restartCore, .reloadConfig,
             .setInboundMode, .setOutboundMode, .captureNetworkSnapshot, .recoverNetwork:
            return false
        }
    }

    public func encode(to encoder: any Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .handshake(clientName, clientVersion):
            try container.encode("handshake", forKey: .method)
            try container.encode(
                IPCHandshakeParams(clientName: clientName, clientVersion: clientVersion),
                forKey: .params
            )
        case .ping:
            try container.encode("ping", forKey: .method)
        case .getStatus:
            try container.encode("get_status", forKey: .method)
        case let .startCore(configPath, workingDir, tempDir, inboundMode, outboundMode):
            try container.encode("start_core", forKey: .method)
            try container.encode(
                IPCStartCoreParams(
                    configPath: configPath,
                    workingDir: workingDir,
                    tempDir: tempDir,
                    inboundMode: inboundMode,
                    outboundMode: outboundMode
                ),
                forKey: .params
            )
        case let .stopCore(gracefulTimeoutMS):
            try container.encode("stop_core", forKey: .method)
            try container.encode(IPCStopCoreParams(gracefulTimeoutMS: gracefulTimeoutMS), forKey: .params)
        case let .restartCore(configPath, workingDir, tempDir, gracefulTimeoutMS):
            try container.encode("restart_core", forKey: .method)
            try container.encode(
                IPCRestartCoreParams(
                    configPath: configPath,
                    workingDir: workingDir,
                    tempDir: tempDir,
                    gracefulTimeoutMS: gracefulTimeoutMS
                ),
                forKey: .params
            )
        case let .reloadConfig(configPath):
            try container.encode("reload_config", forKey: .method)
            try container.encode(IPCReloadConfigParams(configPath: configPath), forKey: .params)
        case let .setInboundMode(mode):
            try container.encode("set_inbound_mode", forKey: .method)
            try container.encode(IPCInboundModeParams(mode: mode), forKey: .params)
        case let .setOutboundMode(mode):
            try container.encode("set_outbound_mode", forKey: .method)
            try container.encode(IPCOutboundModeParams(mode: mode), forKey: .params)
        case .captureNetworkSnapshot:
            try container.encode("capture_network_snapshot", forKey: .method)
        case let .recoverNetwork(force):
            try container.encode("recover_network", forKey: .method)
            try container.encode(IPCRecoverParams(force: force), forKey: .params)
        case .getControlAPICredentials:
            try container.encode("get_control_api_credentials", forKey: .method)
        }
    }
}

public struct IPCRequestEnvelope: Encodable, Sendable {
    public let version: UInt16
    public let id: UInt64
    public let payload: IPCRequest

    public init(id: UInt64, payload: IPCRequest) {
        version = TsubasaXIPCConstants.protocolVersion
        self.id = id
        self.payload = payload
    }
}

private struct IPCHandshakeParams: Encodable {
    let clientName: String
    let clientVersion: String
    enum CodingKeys: String, CodingKey {
        case clientName = "client_name"
        case clientVersion = "client_version"
    }
}

private struct IPCStartCoreParams: Encodable {
    let configPath: String
    let workingDir: String?
    let tempDir: String?
    let inboundMode: IPCInboundMode
    let outboundMode: IPCOutboundMode
    enum CodingKeys: String, CodingKey {
        case configPath = "config_path"
        case workingDir = "working_dir"
        case tempDir = "temp_dir"
        case inboundMode = "inbound_mode"
        case outboundMode = "outbound_mode"
    }
}

private struct IPCStopCoreParams: Encodable {
    let gracefulTimeoutMS: UInt64
    enum CodingKeys: String, CodingKey {
        case gracefulTimeoutMS = "graceful_timeout_ms"
    }
}

private struct IPCRestartCoreParams: Encodable {
    let configPath: String
    let workingDir: String?
    let tempDir: String?
    let gracefulTimeoutMS: UInt64
    enum CodingKeys: String, CodingKey {
        case configPath = "config_path"
        case workingDir = "working_dir"
        case tempDir = "temp_dir"
        case gracefulTimeoutMS = "graceful_timeout_ms"
    }
}

private struct IPCReloadConfigParams: Encodable {
    let configPath: String
    enum CodingKeys: String, CodingKey {
        case configPath = "config_path"
    }
}

private struct IPCInboundModeParams: Encodable {
    let mode: IPCInboundMode
}

private struct IPCOutboundModeParams: Encodable {
    let mode: IPCOutboundMode
}

private struct IPCRecoverParams: Encodable {
    let force: Bool
}
