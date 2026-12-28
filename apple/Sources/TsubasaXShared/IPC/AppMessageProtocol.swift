import Foundation

public enum AppMessageAction: String, Codable, Sendable {
    case status
    case groups
    case connections
    case logs
    case telemetry
    case setMode = "set_mode"
    case selectOutbound = "select_outbound"
    case closeConnection = "close_connection"
    case closeAllConnections = "close_all_connections"
    case closeConnectionsByRule = "close_connections_by_rule"
    case tryRule = "try_rule"
    case dnsDecisions = "dns_decisions"
    case urlTestOutbound = "url_test_outbound"
    case urlTestGroup = "url_test_group"
    case resetNetwork = "reset_network"
    case reclaimMemory = "reclaim_memory"
    case controlRoute = "control_route"
}

public struct AppMessageRequest: Codable, Sendable, Equatable {
    public let action: AppMessageAction
    public let method: String?
    public let mode: String?
    public let group: String?
    public let outbound: String?
    public let connectionID: String?
    public let testURL: String?
    public let timeoutMS: Int32?
    public let limit: Int32?
    public let sinceSeq: UInt64?
    public let tag: String?
    public let routePath: String?
    public let payloadJSON: String?
    public let domain: String?
    public let ip: String?
    public let network: String?
    public let process: String?
    public let port: Int32?

    public init(
        action: AppMessageAction,
        method: String? = nil,
        mode: String? = nil,
        group: String? = nil,
        outbound: String? = nil,
        connectionID: String? = nil,
        testURL: String? = nil,
        timeoutMS: Int32? = nil,
        limit: Int32? = nil,
        sinceSeq: UInt64? = nil,
        tag: String? = nil,
        routePath: String? = nil,
        payloadJSON: String? = nil,
        domain: String? = nil,
        ip: String? = nil,
        network: String? = nil,
        process: String? = nil,
        port: Int32? = nil
    ) {
        self.action = action
        self.method = method
        self.mode = mode
        self.group = group
        self.outbound = outbound
        self.connectionID = connectionID
        self.testURL = testURL
        self.timeoutMS = timeoutMS
        self.limit = limit
        self.sinceSeq = sinceSeq
        self.tag = tag
        self.routePath = routePath
        self.payloadJSON = payloadJSON
        self.domain = domain
        self.ip = ip
        self.network = network
        self.process = process
        self.port = port
    }

    public static var status: AppMessageRequest {
        AppMessageRequest(action: .status)
    }

    public static var groups: AppMessageRequest {
        AppMessageRequest(action: .groups)
    }

    public static func connections(limit: Int32 = 200) -> AppMessageRequest {
        AppMessageRequest(action: .connections, limit: limit)
    }

    public static func logs(sinceSeq: UInt64 = 0, limit: Int32 = 150) -> AppMessageRequest {
        AppMessageRequest(action: .logs, limit: limit, sinceSeq: sinceSeq)
    }

    public static func setMode(_ mode: OutboundMode) -> AppMessageRequest {
        AppMessageRequest(action: .setMode, mode: mode.clashModeName)
    }

    public static func selectOutbound(group: String, outbound: String) -> AppMessageRequest {
        AppMessageRequest(action: .selectOutbound, group: group, outbound: outbound)
    }

    public static func closeConnectionsByRule(matcherJSON: String) -> AppMessageRequest {
        AppMessageRequest(action: .closeConnectionsByRule, payloadJSON: matcherJSON)
    }

    public static func tryRule(
        domain: String = "",
        ip: String = "",
        network: String = "tcp",
        process: String = "",
        port: Int32 = 443
    ) -> AppMessageRequest {
        AppMessageRequest(
            action: .tryRule,
            domain: domain,
            ip: ip,
            network: network,
            process: process,
            port: port
        )
    }

    public static func dnsDecisions(limit: Int32 = 64) -> AppMessageRequest {
        AppMessageRequest(action: .dnsDecisions, limit: limit)
    }

    public static func controlRoute(
        method: String = "GET",
        path: String,
        payloadJSON: String? = nil
    ) -> AppMessageRequest {
        AppMessageRequest(
            action: .controlRoute,
            method: method,
            routePath: path,
            payloadJSON: payloadJSON
        )
    }
}

public struct AppMessageResponse: Codable, Sendable, Equatable {
    public let ok: Bool
    public let error: String?
    public let payloadJSON: String?
    public let delayMS: Int32?
    public let logs: [TsubasaXLogEntry]?

    public init(
        ok: Bool,
        error: String? = nil,
        payloadJSON: String? = nil,
        delayMS: Int32? = nil,
        logs: [TsubasaXLogEntry]? = nil
    ) {
        self.ok = ok
        self.error = error
        self.payloadJSON = payloadJSON
        self.delayMS = delayMS
        self.logs = logs
    }

    public static func success(payloadJSON: String? = nil, delayMS: Int32? = nil) -> AppMessageResponse {
        AppMessageResponse(ok: true, payloadJSON: payloadJSON, delayMS: delayMS)
    }

    public static func successLogs(_ logs: [TsubasaXLogEntry]) -> AppMessageResponse {
        AppMessageResponse(ok: true, logs: logs)
    }

    public static func failure(_ message: String) -> AppMessageResponse {
        AppMessageResponse(ok: false, error: message)
    }
}

public struct SharedRuntimeMetadata: Codable, Sendable, Equatable {
    public let generatedAt: Date
    public let outboundMode: OutboundMode
    public let enableIPv6: Bool
    public let conservativeMTU: Bool
    public let includeAllNetworks: Bool
    public let excludeLocalNetworks: Bool
    public let excludeAPNs: Bool
    public let excludeCellularServices: Bool
    public let serverHosts: [String]
    public let tunIPv4: String
    public let tunIPv6: String
    public let meshEnabled: Bool

    public init(
        generatedAt: Date = Date(),
        outboundMode: OutboundMode,
        enableIPv6: Bool,
        conservativeMTU: Bool,
        includeAllNetworks: Bool,
        excludeLocalNetworks: Bool,
        excludeAPNs: Bool,
        excludeCellularServices: Bool,
        serverHosts: [String],
        tunIPv4: String,
        tunIPv6: String,
        meshEnabled: Bool = false
    ) {
        self.generatedAt = generatedAt
        self.outboundMode = outboundMode
        self.enableIPv6 = enableIPv6
        self.conservativeMTU = conservativeMTU
        self.includeAllNetworks = includeAllNetworks
        self.excludeLocalNetworks = excludeLocalNetworks
        self.excludeAPNs = excludeAPNs
        self.excludeCellularServices = excludeCellularServices
        self.serverHosts = serverHosts
        self.tunIPv4 = tunIPv4
        self.tunIPv6 = tunIPv6
        self.meshEnabled = meshEnabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        generatedAt = try container.decode(Date.self, forKey: .generatedAt)
        outboundMode = try container.decode(OutboundMode.self, forKey: .outboundMode)
        enableIPv6 = try container.decode(Bool.self, forKey: .enableIPv6)
        conservativeMTU = try container.decode(Bool.self, forKey: .conservativeMTU)
        includeAllNetworks = try container.decode(Bool.self, forKey: .includeAllNetworks)
        excludeLocalNetworks = try container.decode(Bool.self, forKey: .excludeLocalNetworks)
        excludeAPNs = try container.decode(Bool.self, forKey: .excludeAPNs)
        excludeCellularServices = try container.decode(Bool.self, forKey: .excludeCellularServices)
        serverHosts = try container.decode([String].self, forKey: .serverHosts)
        tunIPv4 = try container.decode(String.self, forKey: .tunIPv4)
        tunIPv6 = try container.decode(String.self, forKey: .tunIPv6)
        meshEnabled = try container.decodeIfPresent(Bool.self, forKey: .meshEnabled) ?? false
    }
}
