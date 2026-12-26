import Foundation

public struct ConnectionRuleMatcher: Codable, Sendable, Equatable {
    public var kind: String?
    public var pattern: String?
    public var domain: [String]?
    public var domainSuffix: [String]?
    public var domainKeyword: [String]?
    public var domainRegex: [String]?
    public var ipCIDR: [String]?
    public var processName: [String]?

    enum CodingKeys: String, CodingKey {
        case kind
        case pattern
        case domain
        case domainSuffix = "domain_suffix"
        case domainKeyword = "domain_keyword"
        case domainRegex = "domain_regex"
        case ipCIDR = "ip_cidr"
        case processName = "process_name"
    }

    public init(
        kind: String? = nil,
        pattern: String? = nil,
        domain: [String]? = nil,
        domainSuffix: [String]? = nil,
        domainKeyword: [String]? = nil,
        domainRegex: [String]? = nil,
        ipCIDR: [String]? = nil,
        processName: [String]? = nil
    ) {
        self.kind = kind
        self.pattern = pattern
        self.domain = domain
        self.domainSuffix = domainSuffix
        self.domainKeyword = domainKeyword
        self.domainRegex = domainRegex
        self.ipCIDR = ipCIDR
        self.processName = processName
    }

    public static func from(kind: RuleMatcherKind, pattern: String) -> ConnectionRuleMatcher {
        ConnectionRuleMatcher(kind: kind.rawValue, pattern: pattern)
    }

    public static func from(rule: UserRule) -> ConnectionRuleMatcher {
        ConnectionRuleMatcher(kind: rule.kind.rawValue, pattern: rule.pattern)
    }
}

public struct CloseConnectionsByRuleResponse: Codable, Sendable, Equatable {
    public let closed: Int
    public let closedIDs: [String]

    enum CodingKeys: String, CodingKey {
        case closed
        case closedIDs = "closed_ids"
    }

    public init(closed: Int = 0, closedIDs: [String] = []) {
        self.closed = closed
        self.closedIDs = closedIDs
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        closed = try container.decodeIfPresent(Int.self, forKey: .closed) ?? 0
        closedIDs = try container.decodeIfPresent([String].self, forKey: .closedIDs) ?? []
    }
}

public struct RuleTryResult: Codable, Sendable, Equatable {
    public let domain: String
    public let ip: String
    public let port: Int
    public let network: String
    public let mode: String
    public let matched: Bool
    public let ruleIndex: Int
    public let rule: String
    public let action: String
    public let outbound: String
    public let resolvedOutbound: String
    public let chain: [String]
    public let dnsServer: String
    public let dnsRule: String
    public let dnsAction: String

    enum CodingKeys: String, CodingKey {
        case domain
        case ip
        case port
        case network
        case mode
        case matched
        case ruleIndex = "rule_index"
        case rule
        case action
        case outbound
        case resolvedOutbound = "resolved_outbound"
        case chain
        case dnsServer = "dns_server"
        case dnsRule = "dns_rule"
        case dnsAction = "dns_action"
    }

    public init(
        domain: String = "",
        ip: String = "",
        port: Int = 443,
        network: String = "tcp",
        mode: String = "Rule",
        matched: Bool = false,
        ruleIndex: Int = -1,
        rule: String = "",
        action: String = "",
        outbound: String = "",
        resolvedOutbound: String = "",
        chain: [String] = [],
        dnsServer: String = "",
        dnsRule: String = "",
        dnsAction: String = ""
    ) {
        self.domain = domain
        self.ip = ip
        self.port = port
        self.network = network
        self.mode = mode
        self.matched = matched
        self.ruleIndex = ruleIndex
        self.rule = rule
        self.action = action
        self.outbound = outbound
        self.resolvedOutbound = resolvedOutbound
        self.chain = chain
        self.dnsServer = dnsServer
        self.dnsRule = dnsRule
        self.dnsAction = dnsAction
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        domain = try container.decodeIfPresent(String.self, forKey: .domain) ?? ""
        ip = try container.decodeIfPresent(String.self, forKey: .ip) ?? ""
        port = try container.decodeIfPresent(Int.self, forKey: .port) ?? 443
        network = try container.decodeIfPresent(String.self, forKey: .network) ?? "tcp"
        mode = try container.decodeIfPresent(String.self, forKey: .mode) ?? "Rule"
        matched = try container.decodeIfPresent(Bool.self, forKey: .matched) ?? false
        ruleIndex = try container.decodeIfPresent(Int.self, forKey: .ruleIndex) ?? -1
        rule = try container.decodeIfPresent(String.self, forKey: .rule) ?? ""
        action = try container.decodeIfPresent(String.self, forKey: .action) ?? ""
        outbound = try container.decodeIfPresent(String.self, forKey: .outbound) ?? ""
        resolvedOutbound = try container.decodeIfPresent(String.self, forKey: .resolvedOutbound) ?? ""
        chain = try container.decodeIfPresent([String].self, forKey: .chain) ?? []
        dnsServer = try container.decodeIfPresent(String.self, forKey: .dnsServer) ?? ""
        dnsRule = try container.decodeIfPresent(String.self, forKey: .dnsRule) ?? ""
        dnsAction = try container.decodeIfPresent(String.self, forKey: .dnsAction) ?? ""
    }
}

public struct DNSDecisionRecord: Codable, Sendable, Equatable, Identifiable {
    public let id: UInt64
    public let timestamp: Date
    public let domain: String
    public let queryType: String
    public let server: String
    public let serverType: String
    public let rcode: String
    public let answers: [String]
    public let isFakeIP: Bool
    public let latencyMS: Double
    public let matchedRule: String
    public let action: String
    public let outbound: String
    public let resolvedOutbound: String

    enum CodingKeys: String, CodingKey {
        case id
        case timestamp
        case domain
        case queryType = "query_type"
        case server
        case serverType = "server_type"
        case rcode
        case answers
        case isFakeIP = "is_fakeip"
        case latencyMS = "latency_ms"
        case matchedRule = "matched_rule"
        case action
        case outbound
        case resolvedOutbound = "resolved_outbound"
    }

    public init(
        id: UInt64,
        timestamp: Date = Date(),
        domain: String,
        queryType: String = "A",
        server: String = "",
        serverType: String = "",
        rcode: String = "",
        answers: [String] = [],
        isFakeIP: Bool = false,
        latencyMS: Double = 0,
        matchedRule: String = "",
        action: String = "",
        outbound: String = "",
        resolvedOutbound: String = ""
    ) {
        self.id = id
        self.timestamp = timestamp
        self.domain = domain
        self.queryType = queryType
        self.server = server
        self.serverType = serverType
        self.rcode = rcode
        self.answers = answers
        self.isFakeIP = isFakeIP
        self.latencyMS = latencyMS
        self.matchedRule = matchedRule
        self.action = action
        self.outbound = outbound
        self.resolvedOutbound = resolvedOutbound
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UInt64.self, forKey: .id)
        timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp) ?? Date(timeIntervalSince1970: 0)
        domain = try container.decodeIfPresent(String.self, forKey: .domain) ?? ""
        queryType = try container.decodeIfPresent(String.self, forKey: .queryType) ?? ""
        server = try container.decodeIfPresent(String.self, forKey: .server) ?? ""
        serverType = try container.decodeIfPresent(String.self, forKey: .serverType) ?? ""
        rcode = try container.decodeIfPresent(String.self, forKey: .rcode) ?? ""
        answers = try container.decodeIfPresent([String].self, forKey: .answers) ?? []
        isFakeIP = try container.decodeIfPresent(Bool.self, forKey: .isFakeIP) ?? false
        latencyMS = try container.decodeIfPresent(Double.self, forKey: .latencyMS) ?? 0
        matchedRule = try container.decodeIfPresent(String.self, forKey: .matchedRule) ?? ""
        action = try container.decodeIfPresent(String.self, forKey: .action) ?? ""
        outbound = try container.decodeIfPresent(String.self, forKey: .outbound) ?? ""
        resolvedOutbound = try container.decodeIfPresent(String.self, forKey: .resolvedOutbound) ?? ""
    }
}

public struct DNSDecisionsSnapshot: Codable, Sendable, Equatable {
    public let capacity: Int
    public let count: Int
    public let lowMemory: Bool
    public let decisions: [DNSDecisionRecord]

    enum CodingKeys: String, CodingKey {
        case capacity
        case count
        case lowMemory = "low_memory"
        case decisions
    }

    public init(
        capacity: Int = 0,
        count: Int = 0,
        lowMemory: Bool = false,
        decisions: [DNSDecisionRecord] = []
    ) {
        self.capacity = capacity
        self.count = count
        self.lowMemory = lowMemory
        self.decisions = decisions
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        capacity = try container.decodeIfPresent(Int.self, forKey: .capacity) ?? 0
        count = try container.decodeIfPresent(Int.self, forKey: .count) ?? 0
        lowMemory = try container.decodeIfPresent(Bool.self, forKey: .lowMemory) ?? false
        decisions = try container.decodeIfPresent([DNSDecisionRecord].self, forKey: .decisions) ?? []
    }
}
