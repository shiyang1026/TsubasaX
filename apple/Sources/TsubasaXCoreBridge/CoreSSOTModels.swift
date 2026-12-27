import Foundation
import TsubasaXShared

public struct CoreSSOTNodeDTO: Codable, Sendable, Equatable {
    public let name: String
    public let server: String
    public let password: String
    public let transport: String
    public let obfs: Bool
    public let obfsPrefix: String
    public let sni: String?
    public let pin: String?
    public let look: String?
    public let hello: String?
    public let ip: String?
    public let via: String?
    public let also: String?

    enum CodingKeys: String, CodingKey {
        case name
        case server
        case password
        case transport
        case obfs
        case obfsPrefix = "obfs_prefix"
        case sni
        case pin
        case look
        case hello
        case ip
        case via
        case also
    }

    public init(
        name: String,
        server: String,
        password: String,
        transport: String = "udp",
        obfs: Bool = false,
        obfsPrefix: String = "",
        sni: String? = nil,
        pin: String? = nil,
        look: String? = nil,
        hello: String? = nil,
        ip: String? = nil,
        via: String? = nil,
        also: String? = nil
    ) {
        self.name = name
        self.server = server
        self.password = password
        self.transport = transport
        self.obfs = obfs
        self.obfsPrefix = obfsPrefix
        self.sni = sni
        self.pin = pin
        self.look = look
        self.hello = hello
        self.ip = ip
        self.via = via
        self.also = also
    }

    public init(parsed: ParsedTsubasaURI) {
        self.init(
            name: parsed.name,
            server: parsed.server,
            password: parsed.password,
            transport: parsed.transport,
            obfs: parsed.obfs,
            obfsPrefix: parsed.obfsPrefix,
            sni: parsed.sni.isEmpty ? nil : parsed.sni,
            pin: parsed.pin.isEmpty ? nil : parsed.pin,
            look: parsed.look.isEmpty ? nil : parsed.look,
            hello: parsed.hello.isEmpty ? nil : parsed.hello,
            ip: parsed.ip.isEmpty ? nil : parsed.ip,
            via: parsed.via.isEmpty ? nil : parsed.via,
            also: parsed.also.isEmpty ? nil : parsed.also
        )
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decode(String.self, forKey: .name)
        server = try container.decode(String.self, forKey: .server)
        password = try container.decode(String.self, forKey: .password)
        transport = try container.decodeIfPresent(String.self, forKey: .transport) ?? "udp"
        obfs = try container.decodeIfPresent(Bool.self, forKey: .obfs) ?? false
        obfsPrefix = try container.decodeIfPresent(String.self, forKey: .obfsPrefix) ?? ""
        sni = try container.decodeIfPresent(String.self, forKey: .sni)
        pin = try container.decodeIfPresent(String.self, forKey: .pin)
        look = try container.decodeIfPresent(String.self, forKey: .look)
        hello = try container.decodeIfPresent(String.self, forKey: .hello)
        ip = try container.decodeIfPresent(String.self, forKey: .ip)
        via = try container.decodeIfPresent(String.self, forKey: .via)
        also = try container.decodeIfPresent(String.self, forKey: .also)
    }

    public func toParsedTsubasaURI() -> ParsedTsubasaURI {
        ParsedTsubasaURI(
            name: name,
            server: server,
            password: password,
            transport: transport,
            obfs: obfs,
            obfsPrefix: obfsPrefix,
            sni: sni ?? "",
            pin: pin ?? "",
            look: look ?? "",
            hello: hello ?? "",
            ip: ip ?? "",
            via: via ?? "",
            also: also ?? ""
        )
    }
}

public struct CoreSSOTSubscriptionResponse: Codable, Sendable, Equatable {
    public let nodes: [CoreSSOTNodeDTO]

    public init(nodes: [CoreSSOTNodeDTO]) {
        self.nodes = nodes
    }
}

public struct CoreSSOTFormatURIResponse: Codable, Sendable, Equatable {
    public let uri: String

    public init(uri: String) {
        self.uri = uri
    }
}

public struct CoreSSOTAppNodeInput: Codable, Sendable, Equatable {
    public let name: String
    public let server: String
    public let tcpServer: String?
    public let password: String?
    public let psk: String?
    public let viaPassword: String?
    public let viaPSK: String?
    public let transport: String?
    public let obfs: Bool?
    public let obfsPrefix: String?
    public let sni: String?
    public let pin: String?
    public let look: String?
    public let hello: String?
    public let ip: String?
    public let also: [String]?
    public let protocolOptions: TsubasaProtocolOptions?
    public let enabled: Bool?

    enum CodingKeys: String, CodingKey {
        case name
        case server
        case tcpServer = "tcp_server"
        case password
        case psk
        case viaPassword = "via_password"
        case viaPSK = "via_psk"
        case transport
        case obfs
        case obfsPrefix = "obfs_prefix"
        case sni
        case pin
        case look
        case hello
        case ip
        case also
        case protocolOptions = "protocol"
        case enabled
    }

    public init(
        name: String,
        server: String,
        tcpServer: String? = nil,
        password: String? = nil,
        psk: String? = nil,
        viaPassword: String? = nil,
        viaPSK: String? = nil,
        transport: String? = nil,
        obfs: Bool? = nil,
        obfsPrefix: String? = nil,
        sni: String? = nil,
        pin: String? = nil,
        look: String? = nil,
        hello: String? = nil,
        ip: String? = nil,
        also: [String]? = nil,
        protocolOptions: TsubasaProtocolOptions? = nil,
        enabled: Bool? = nil
    ) {
        self.name = name
        self.server = server
        self.tcpServer = tcpServer
        self.password = password
        self.psk = psk
        self.viaPassword = viaPassword
        self.viaPSK = viaPSK
        self.transport = transport
        self.obfs = obfs
        self.obfsPrefix = obfsPrefix
        self.sni = sni
        self.pin = pin
        self.look = look
        self.hello = hello
        self.ip = ip
        self.also = also
        self.protocolOptions = protocolOptions
        self.enabled = enabled
    }
}

public struct CoreSSOTCustomGroupInput: Codable, Sendable, Equatable {
    public let tag: String
    public let type: String
    public let outbounds: [String]
    public let defaultMember: String?
    public let url: String?
    public let interval: String?
    public let tolerance: UInt16?
    public let idleTimeout: String?
    public let strategy: String?
    public let interruptExistConnections: Bool?

    enum CodingKeys: String, CodingKey {
        case tag
        case type
        case outbounds
        case defaultMember = "default"
        case url
        case interval
        case tolerance
        case idleTimeout = "idle_timeout"
        case strategy
        case interruptExistConnections = "interrupt_exist_connections"
    }

    public init(
        tag: String,
        type: String,
        outbounds: [String],
        defaultMember: String? = nil,
        url: String? = nil,
        interval: String? = nil,
        tolerance: UInt16? = nil,
        idleTimeout: String? = nil,
        strategy: String? = nil,
        interruptExistConnections: Bool? = nil
    ) {
        self.tag = tag
        self.type = type
        self.outbounds = outbounds
        self.defaultMember = defaultMember
        self.url = url
        self.interval = interval
        self.tolerance = tolerance
        self.idleTimeout = idleTimeout
        self.strategy = strategy
        self.interruptExistConnections = interruptExistConnections
    }
}

public struct CoreSSOTUserRuleInput: Codable, Sendable, Equatable {
    public let kind: String?
    public let pattern: String?
    public let domain: [String]?
    public let domainSuffix: [String]?
    public let domainKeyword: [String]?
    public let domainRegex: [String]?
    public let ipCIDR: [String]?
    public let processName: [String]?
    public let outbound: String?
    public let reject: Bool?
    public let enabled: Bool?

    enum CodingKeys: String, CodingKey {
        case kind
        case pattern
        case domain
        case domainSuffix = "domain_suffix"
        case domainKeyword = "domain_keyword"
        case domainRegex = "domain_regex"
        case ipCIDR = "ip_cidr"
        case processName = "process_name"
        case outbound
        case reject
        case enabled
    }

    public init(
        kind: String? = nil,
        pattern: String? = nil,
        domain: [String]? = nil,
        domainSuffix: [String]? = nil,
        domainKeyword: [String]? = nil,
        domainRegex: [String]? = nil,
        ipCIDR: [String]? = nil,
        processName: [String]? = nil,
        outbound: String? = nil,
        reject: Bool? = nil,
        enabled: Bool? = nil
    ) {
        self.kind = kind
        self.pattern = pattern
        self.domain = domain
        self.domainSuffix = domainSuffix
        self.domainKeyword = domainKeyword
        self.domainRegex = domainRegex
        self.ipCIDR = ipCIDR
        self.processName = processName
        self.outbound = outbound
        self.reject = reject
        self.enabled = enabled
    }
}

public struct CoreSSOTDNSInput: Codable, Sendable, Equatable {
    public let disableFakeIP: Bool?
    public let fakeIPv4Range: String?
    public let fakeIPv6Range: String?
    public let remoteProtocol: String?
    public let remoteServer: String?
    public let remotePort: UInt16?
    public let remotePath: String?
    public let directProtocol: String?
    public let directServer: String?
    public let directPort: UInt16?
    public let directPath: String?
    public let bootstrapServer: String?
    public let enableIPv6: Bool?

    enum CodingKeys: String, CodingKey {
        case disableFakeIP = "disable_fakeip"
        case fakeIPv4Range = "fakeip_v4_range"
        case fakeIPv6Range = "fakeip_v6_range"
        case remoteProtocol = "remote_protocol"
        case remoteServer = "remote_server"
        case remotePort = "remote_port"
        case remotePath = "remote_path"
        case directProtocol = "direct_protocol"
        case directServer = "direct_server"
        case directPort = "direct_port"
        case directPath = "direct_path"
        case bootstrapServer = "bootstrap_server"
        case enableIPv6 = "enable_ipv6"
    }

    public init(
        disableFakeIP: Bool? = nil,
        fakeIPv4Range: String? = nil,
        fakeIPv6Range: String? = nil,
        remoteProtocol: String? = nil,
        remoteServer: String? = nil,
        remotePort: UInt16? = nil,
        remotePath: String? = nil,
        directProtocol: String? = nil,
        directServer: String? = nil,
        directPort: UInt16? = nil,
        directPath: String? = nil,
        bootstrapServer: String? = nil,
        enableIPv6: Bool? = nil
    ) {
        self.disableFakeIP = disableFakeIP
        self.fakeIPv4Range = fakeIPv4Range
        self.fakeIPv6Range = fakeIPv6Range
        self.remoteProtocol = remoteProtocol
        self.remoteServer = remoteServer
        self.remotePort = remotePort
        self.remotePath = remotePath
        self.directProtocol = directProtocol
        self.directServer = directServer
        self.directPort = directPort
        self.directPath = directPath
        self.bootstrapServer = bootstrapServer
        self.enableIPv6 = enableIPv6
    }
}

public struct CoreSSOTTUNInput: Codable, Sendable, Equatable {
    public let interfaceName: String?
    public let mtu: UInt32?
    public let stack: String?
    public let autoRoute: Bool?
    public let strictRoute: Bool?
    public let ipv4Address: String?
    public let ipv6Address: String?
    public let includeAllNetworks: Bool?
    public let conservativeMTU: Bool?
    public let excludeLocalAndContinuity: Bool?
    public let routeExcludeAddress: [String]?
    public let includePackage: [String]?
    public let excludePackage: [String]?

    enum CodingKeys: String, CodingKey {
        case interfaceName = "interface_name"
        case mtu
        case stack
        case autoRoute = "auto_route"
        case strictRoute = "strict_route"
        case ipv4Address = "ipv4_address"
        case ipv6Address = "ipv6_address"
        case includeAllNetworks = "include_all_networks"
        case conservativeMTU = "conservative_mtu"
        case excludeLocalAndContinuity = "exclude_local_and_continuity"
        case routeExcludeAddress = "route_exclude_address"
        case includePackage = "include_package"
        case excludePackage = "exclude_package"
    }

    public init(
        interfaceName: String? = nil,
        mtu: UInt32? = nil,
        stack: String? = nil,
        autoRoute: Bool? = nil,
        strictRoute: Bool? = nil,
        ipv4Address: String? = nil,
        ipv6Address: String? = nil,
        includeAllNetworks: Bool? = nil,
        conservativeMTU: Bool? = nil,
        excludeLocalAndContinuity: Bool? = nil,
        routeExcludeAddress: [String]? = nil,
        includePackage: [String]? = nil,
        excludePackage: [String]? = nil
    ) {
        self.interfaceName = interfaceName
        self.mtu = mtu
        self.stack = stack
        self.autoRoute = autoRoute
        self.strictRoute = strictRoute
        self.ipv4Address = ipv4Address
        self.ipv6Address = ipv6Address
        self.includeAllNetworks = includeAllNetworks
        self.conservativeMTU = conservativeMTU
        self.excludeLocalAndContinuity = excludeLocalAndContinuity
        self.routeExcludeAddress = routeExcludeAddress
        self.includePackage = includePackage
        self.excludePackage = excludePackage
    }
}

public struct CoreSSOTControlAPIInput: Codable, Sendable, Equatable {
    public let listen: String?
    public let secret: String?
    public let externalUI: String?
    public let allowedOrigins: [String]?

    enum CodingKeys: String, CodingKey {
        case listen
        case secret
        case externalUI = "external_ui"
        case allowedOrigins = "allowed_origins"
    }

    public init(
        listen: String? = nil,
        secret: String? = nil,
        externalUI: String? = nil,
        allowedOrigins: [String]? = nil
    ) {
        self.listen = listen
        self.secret = secret
        self.externalUI = externalUI
        self.allowedOrigins = allowedOrigins
    }
}
