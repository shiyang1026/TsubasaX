import Foundation

public struct TsubasaNode: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var server: String
    // Pre-derived 64-char hex Argon2id PSK persisted for Extension execution (never runs KDF in Extension).
    public var derivedPSK: String
    public var derivedViaPSK: String
    public var transport: String
    public var obfs: Bool
    public var obfsPrefix: String
    public var sni: String
    public var pin: String
    public var look: String
    public var hello: String
    public var ip: String
    public var also: [String]
    public var protocolOptions: TsubasaProtocolOptions?
    public var subscriptionID: UUID?
    public var enabled: Bool

    public init(
        id: UUID = UUID(),
        name: String,
        server: String,
        derivedPSK: String = "",
        derivedViaPSK: String = "",
        transport: String = "udp",
        obfs: Bool = false,
        obfsPrefix: String = "",
        sni: String = "",
        pin: String = "",
        look: String = "",
        hello: String = "",
        ip: String = "",
        also: [String] = [],
        protocolOptions: TsubasaProtocolOptions? = nil,
        subscriptionID: UUID? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.server = server
        self.derivedPSK = derivedPSK
        self.derivedViaPSK = derivedViaPSK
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
        self.subscriptionID = subscriptionID
        self.enabled = enabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        name = try container.decode(String.self, forKey: .name)
        server = try container.decode(String.self, forKey: .server)
        derivedPSK = try container.decodeIfPresent(String.self, forKey: .derivedPSK) ?? ""
        derivedViaPSK = try container.decodeIfPresent(String.self, forKey: .derivedViaPSK) ?? ""
        transport = try container.decodeIfPresent(String.self, forKey: .transport) ?? "udp"
        obfs = try container.decodeIfPresent(Bool.self, forKey: .obfs) ?? false
        obfsPrefix = try container.decodeIfPresent(String.self, forKey: .obfsPrefix) ?? ""
        sni = try container.decodeIfPresent(String.self, forKey: .sni) ?? ""
        pin = try container.decodeIfPresent(String.self, forKey: .pin) ?? ""
        look = try container.decodeIfPresent(String.self, forKey: .look) ?? ""
        hello = try container.decodeIfPresent(String.self, forKey: .hello) ?? ""
        ip = try container.decodeIfPresent(String.self, forKey: .ip) ?? ""
        also = try container.decodeIfPresent([String].self, forKey: .also) ?? []
        protocolOptions = try container.decodeIfPresent(TsubasaProtocolOptions.self, forKey: .protocolOptions)
        subscriptionID = try container.decodeIfPresent(UUID.self, forKey: .subscriptionID)
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

public struct SubscriptionSource: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var url: String
    public var cadence: SubscriptionCadence
    public var etag: String?
    public var lastUpdatedAt: Date?
    public var lastError: String?
    public var nodeCount: Int
    public var enabled: Bool
    public var userInfo: SubscriptionUserInfo?

    public init(
        id: UUID = UUID(),
        name: String,
        url: String,
        cadence: SubscriptionCadence = .daily,
        etag: String? = nil,
        lastUpdatedAt: Date? = nil,
        lastError: String? = nil,
        nodeCount: Int = 0,
        enabled: Bool = true,
        userInfo: SubscriptionUserInfo? = nil
    ) {
        self.id = id
        self.name = name
        self.url = url
        self.cadence = cadence
        self.etag = etag
        self.lastUpdatedAt = lastUpdatedAt
        self.lastError = lastError
        self.nodeCount = nodeCount
        self.enabled = enabled
        self.userInfo = userInfo
    }
}

public enum CustomGroupType: String, Codable, Sendable, CaseIterable, Identifiable {
    case selector
    case urltest
    case fallback
    case loadbalance

    public var id: String {
        rawValue
    }
}

public struct CustomGroupConfig: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var tag: String
    public var groupType: CustomGroupType
    public var outbounds: [String]
    public var defaultMember: String?
    public var url: String?
    public var interval: String?
    public var toleranceMS: UInt16?
    public var strategy: String?
    public var interruptExistConnections: Bool

    public init(
        id: UUID = UUID(),
        tag: String,
        groupType: CustomGroupType = .selector,
        outbounds: [String],
        defaultMember: String? = nil,
        url: String? = nil,
        interval: String? = nil,
        toleranceMS: UInt16? = nil,
        strategy: String? = nil,
        interruptExistConnections: Bool = false
    ) {
        self.id = id
        self.tag = tag
        self.groupType = groupType
        self.outbounds = outbounds
        self.defaultMember = defaultMember
        self.url = url
        self.interval = interval
        self.toleranceMS = toleranceMS
        self.strategy = strategy
        self.interruptExistConnections = interruptExistConnections
    }
}

public enum RuleMatcherKind: String, Codable, Sendable, CaseIterable, Identifiable {
    case domainSuffix = "DOMAIN-SUFFIX"
    case domain = "DOMAIN"
    case domainKeyword = "DOMAIN-KEYWORD"
    case domainRegex = "DOMAIN-REGEX"
    case ipCIDR = "IP-CIDR"
    case processName = "PROCESS-NAME"

    public var id: String {
        rawValue
    }

    public static var iosSupportedCases: [RuleMatcherKind] {
        [.domainSuffix, .domain, .domainKeyword, .domainRegex, .ipCIDR]
    }

    public var isDomainRule: Bool {
        switch self {
        case .domain, .domainSuffix, .domainKeyword, .domainRegex:
            return true
        case .ipCIDR, .processName:
            return false
        }
    }
}

public struct UserRule: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var kind: RuleMatcherKind
    public var pattern: String
    public var outbound: String
    public var reject: Bool
    public var enabled: Bool
    public var note: String

    public init(
        id: UUID = UUID(),
        kind: RuleMatcherKind = .domainSuffix,
        pattern: String,
        outbound: String = TsubasaXConstants.groupDefault,
        reject: Bool = false,
        enabled: Bool = true,
        note: String = ""
    ) {
        self.id = id
        self.kind = kind
        self.pattern = pattern
        self.outbound = outbound
        self.reject = reject
        self.enabled = enabled
        self.note = note
    }
}

public struct AppConfig: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 3

    public var schemaVersion: Int
    public var nodes: [TsubasaNode]
    public var subscriptions: [SubscriptionSource]
    public var customGroups: [CustomGroupConfig]
    public var userRules: [UserRule]
    public var customRuleSets: [CustomRuleSetConfig]
    public var selectedMembers: [String: String]
    public var settings: AppSettings

    public init(
        schemaVersion: Int = AppConfig.currentSchemaVersion,
        nodes: [TsubasaNode] = [],
        subscriptions: [SubscriptionSource] = [],
        customGroups: [CustomGroupConfig] = [],
        userRules: [UserRule] = [],
        customRuleSets: [CustomRuleSetConfig] = [],
        selectedMembers: [String: String] = [:],
        settings: AppSettings = AppSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.nodes = nodes
        self.subscriptions = subscriptions
        self.customGroups = customGroups
        self.userRules = userRules
        self.customRuleSets = customRuleSets
        self.selectedMembers = selectedMembers
        self.settings = settings
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decodeIfPresent(Int.self, forKey: .schemaVersion) ?? 1
        nodes = try container.decodeIfPresent([TsubasaNode].self, forKey: .nodes) ?? []
        subscriptions = try container.decodeIfPresent([SubscriptionSource].self, forKey: .subscriptions) ?? []
        customGroups = try container.decodeIfPresent([CustomGroupConfig].self, forKey: .customGroups) ?? []
        userRules = try container.decodeIfPresent([UserRule].self, forKey: .userRules) ?? []
        customRuleSets = try container.decodeIfPresent([CustomRuleSetConfig].self, forKey: .customRuleSets) ?? []
        selectedMembers = try container.decodeIfPresent([String: String].self, forKey: .selectedMembers) ?? [:]
        settings = try container.decodeIfPresent(AppSettings.self, forKey: .settings) ?? AppSettings()
    }

    public static func defaultConfig(isIOS: Bool) -> AppConfig {
        var config = AppConfig()
        config.settings.mesh.enableDHT = !isIOS
        return config
    }

    public func migrated() -> (config: AppConfig, didMigrate: Bool) {
        guard schemaVersion < Self.currentSchemaVersion else {
            return (self, false)
        }
        var copy = self
        if copy.schemaVersion < 2,
           !copy.settings.mobileNetwork.includeAllNetworks,
           copy.settings.mobileNetwork.tunStack == .gvisor
        {
            copy.settings.mobileNetwork.tunStack = .system
        }
        if copy.schemaVersion < 3,
           copy.settings.logLevel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "info"
        {
            copy.settings.logLevel = AppSettings.defaultLogLevel
        }
        copy.schemaVersion = Self.currentSchemaVersion
        return (copy, true)
    }

    public var activeNodes: [TsubasaNode] {
        nodes.filter(\.enabled)
    }

    public var hasActiveNodes: Bool {
        nodes.contains(where: \.enabled)
    }

    public var activeMeshExits: [MeshExitConfig] {
        guard settings.mesh.enabled else { return [] }
        return settings.mesh.exits.filter {
            $0.enabled
                && !$0.tag.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                && !$0.exitNode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }
    }

    public var canStartCore: Bool {
        hasActiveNodes || settings.mesh.enabled
    }

    public var isMeshOnlyMode: Bool {
        !hasActiveNodes && settings.mesh.enabled
    }

    public mutating func replaceSubscriptionNodes(subscriptionID: UUID, imported: [TsubasaNode]) {
        nodes.removeAll { $0.subscriptionID == subscriptionID }
        var normalized = imported
        for idx in normalized.indices {
            normalized[idx].subscriptionID = subscriptionID
            normalized[idx].enabled = true
        }
        nodes.append(contentsOf: normalized)
        if let idx = subscriptions.firstIndex(where: { $0.id == subscriptionID }) {
            subscriptions[idx].nodeCount = normalized.count
        }
        deduplicateNodeNames()
    }

    public mutating func deduplicateNodeNames() {
        let reserved = TsubasaXConstants.reservedOutboundTags.union(customGroups.map(\.tag))
        var used = reserved
        for idx in nodes.indices {
            let trimmed = nodes[idx].name.trimmingCharacters(in: .whitespacesAndNewlines)
            let base = if trimmed.isEmpty || reserved.contains(trimmed) {
                "node-\(nodes[idx].server)"
            } else {
                trimmed
            }
            var candidate = base
            var suffix = 2
            while used.contains(candidate) {
                candidate = "\(base) (\(suffix))"
                suffix += 1
            }
            used.insert(candidate)
            nodes[idx].name = candidate
        }
    }

    public func effectiveOutboundTags() -> Set<String> {
        var declared = Set(activeNodes.map(\.name))
        declared.insert(TsubasaXConstants.outboundDirect)
        declared.insert(TsubasaXConstants.outboundBlock)
        declared.insert(TsubasaXConstants.groupDefault)
        declared.insert(TsubasaXConstants.groupAI)
        declared.insert(TsubasaXConstants.groupDirectCN)
        if hasActiveNodes || !activeMeshExits.isEmpty {
            declared.insert(TsubasaXConstants.groupAuto)
            declared.insert(TsubasaXConstants.groupFallback)
        }
        if settings.mesh.enabled {
            declared.insert(TsubasaXConstants.meshEndpointTag)
            for exit in activeMeshExits {
                declared.insert(exit.tag.trimmingCharacters(in: .whitespacesAndNewlines))
            }
        }
        for group in customGroups {
            let tag = group.tag.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !tag.isEmpty, !declared.contains(tag) else { continue }
            if group.outbounds.contains(where: { $0 != tag && declared.contains($0) }) {
                declared.insert(tag)
            }
        }
        return declared
    }

    @discardableResult
    public mutating func disableOrphanedUserRules() -> Int {
        let activeTags = effectiveOutboundTags()
        var disabled = 0
        for idx in userRules.indices {
            let rule = userRules[idx]
            if rule.enabled, !rule.reject,
               !activeTags.contains(rule.outbound)
            {
                userRules[idx].enabled = false
                disabled += 1
            }
        }
        for idx in customRuleSets.indices {
            let ruleSet = customRuleSets[idx]
            if ruleSet.enabled, !ruleSet.reject,
               !activeTags.contains(ruleSet.outbound)
            {
                customRuleSets[idx].enabled = false
                disabled += 1
            }
        }
        for (groupTag, selected) in selectedMembers where !activeTags.contains(selected) {
            selectedMembers.removeValue(forKey: groupTag)
        }
        return disabled
    }
}
