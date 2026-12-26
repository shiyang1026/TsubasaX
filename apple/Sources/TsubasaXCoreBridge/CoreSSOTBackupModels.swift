import Foundation
import TsubasaXShared

public enum CoreSSOTBackupExportMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case redacted
    case withCredentials = "with_credentials"

    public var id: String {
        rawValue
    }
}

public enum CoreSSOTBackupApplyMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case merge
    case replace

    public var id: String {
        rawValue
    }
}

public struct CoreSSOTBackupSubscription: Codable, Sendable, Equatable {
    public let name: String
    public let url: String
    public let cadence: String
    public let enabled: Bool

    public init(name: String, url: String, cadence: String = "daily", enabled: Bool = true) {
        self.name = name
        self.url = url
        self.cadence = cadence
        self.enabled = enabled
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        name = try container.decodeIfPresent(String.self, forKey: .name) ?? ""
        url = try container.decode(String.self, forKey: .url)
        cadence = try container.decodeIfPresent(String.self, forKey: .cadence) ?? "daily"
        enabled = try container.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }
}

public struct CoreSSOTBackupUserRule: Codable, Sendable, Equatable {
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
    public let note: String?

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
        case note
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
        enabled: Bool? = nil,
        note: String? = nil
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
        self.note = note
    }
}

public struct CoreSSOTBackupCoreSettings: Codable, Sendable, Equatable {
    public let outboundMode: String?
    public let rulesetCadence: String?
    public let urlTestURL: String?
    public let logLevel: String?
    public let mixedPort: UInt16?
    public let allowLAN: Bool?
    public let dns: CoreSSOTDNSInput?
    public let protocolDefaults: TsubasaProtocolOptions?

    enum CodingKeys: String, CodingKey {
        case outboundMode = "outbound_mode"
        case rulesetCadence = "ruleset_cadence"
        case urlTestURL = "url_test_url"
        case logLevel = "log_level"
        case mixedPort = "mixed_port"
        case allowLAN = "allow_lan"
        case dns
        case protocolDefaults = "protocol_defaults"
    }

    public init(
        outboundMode: String? = nil,
        rulesetCadence: String? = nil,
        urlTestURL: String? = nil,
        logLevel: String? = nil,
        mixedPort: UInt16? = nil,
        allowLAN: Bool? = nil,
        dns: CoreSSOTDNSInput? = nil,
        protocolDefaults: TsubasaProtocolOptions? = nil
    ) {
        self.outboundMode = outboundMode
        self.rulesetCadence = rulesetCadence
        self.urlTestURL = urlTestURL
        self.logLevel = logLevel
        self.mixedPort = mixedPort
        self.allowLAN = allowLAN
        self.dns = dns
        self.protocolDefaults = protocolDefaults
    }
}

public struct CoreSSOTConfigBackup: Codable, Sendable, Equatable {
    public static let currentSchemaVersion = 1

    public let schemaVersion: Int
    public let exportedAt: String
    public let sourcePlatform: String
    public let appVersion: String?
    public let redacted: Bool
    public let manualNodes: [CoreSSOTAppNodeInput]
    public let subscriptions: [CoreSSOTBackupSubscription]
    public let userRules: [CoreSSOTBackupUserRule]
    public let customGroups: [CoreSSOTCustomGroupInput]
    public let customRuleSets: [CoreSSOTCustomRuleSetInput]
    public let selectedMembers: [String: String]?
    public let settings: CoreSSOTBackupCoreSettings

    enum CodingKeys: String, CodingKey {
        case schemaVersion = "schema_version"
        case exportedAt = "exported_at"
        case sourcePlatform = "source_platform"
        case appVersion = "app_version"
        case redacted
        case manualNodes = "manual_nodes"
        case subscriptions
        case userRules = "user_rules"
        case customGroups = "custom_groups"
        case customRuleSets = "custom_rule_sets"
        case selectedMembers = "selected_members"
        case settings
    }

    public init(
        schemaVersion: Int = CoreSSOTConfigBackup.currentSchemaVersion,
        exportedAt: String = Date().ISO8601Format(),
        sourcePlatform: String,
        appVersion: String? = nil,
        redacted: Bool = true,
        manualNodes: [CoreSSOTAppNodeInput] = [],
        subscriptions: [CoreSSOTBackupSubscription] = [],
        userRules: [CoreSSOTBackupUserRule] = [],
        customGroups: [CoreSSOTCustomGroupInput] = [],
        customRuleSets: [CoreSSOTCustomRuleSetInput] = [],
        selectedMembers: [String: String]? = nil,
        settings: CoreSSOTBackupCoreSettings = CoreSSOTBackupCoreSettings()
    ) {
        self.schemaVersion = schemaVersion
        self.exportedAt = exportedAt
        self.sourcePlatform = sourcePlatform
        self.appVersion = appVersion
        self.redacted = redacted
        self.manualNodes = manualNodes
        self.subscriptions = subscriptions
        self.userRules = userRules
        self.customGroups = customGroups
        self.customRuleSets = customRuleSets
        self.selectedMembers = selectedMembers
        self.settings = settings
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        exportedAt = try container.decodeIfPresent(String.self, forKey: .exportedAt) ?? ""
        sourcePlatform = try container.decodeIfPresent(String.self, forKey: .sourcePlatform) ?? ""
        appVersion = try container.decodeIfPresent(String.self, forKey: .appVersion)
        redacted = try container.decodeIfPresent(Bool.self, forKey: .redacted) ?? true
        manualNodes = try container.decodeIfPresent([CoreSSOTAppNodeInput].self, forKey: .manualNodes) ?? []
        subscriptions = try container.decodeIfPresent([CoreSSOTBackupSubscription].self, forKey: .subscriptions) ?? []
        userRules = try container.decodeIfPresent([CoreSSOTBackupUserRule].self, forKey: .userRules) ?? []
        customGroups = try container.decodeIfPresent([CoreSSOTCustomGroupInput].self, forKey: .customGroups) ?? []
        customRuleSets = try container.decodeIfPresent([CoreSSOTCustomRuleSetInput].self, forKey: .customRuleSets) ?? []
        selectedMembers = try container.decodeIfPresent([String: String].self, forKey: .selectedMembers)
        settings = try container.decodeIfPresent(CoreSSOTBackupCoreSettings.self, forKey: .settings)
            ?? CoreSSOTBackupCoreSettings()
    }
}

public struct CoreSSOTBackupExportRequest: Codable, Sendable, Equatable {
    public let mode: CoreSSOTBackupExportMode
    public let backup: CoreSSOTConfigBackup

    public init(mode: CoreSSOTBackupExportMode, backup: CoreSSOTConfigBackup) {
        self.mode = mode
        self.backup = backup
    }
}

public struct CoreSSOTBackupSummary: Codable, Sendable, Equatable {
    public let manualNodeCount: Int
    public let nodesMissingCredentials: Int
    public let subscriptionCount: Int
    public let subscriptionsRedacted: Int
    public let userRuleCount: Int
    public let customGroupCount: Int
    public let customRuleSetCount: Int

    enum CodingKeys: String, CodingKey {
        case manualNodeCount = "manual_node_count"
        case nodesMissingCredentials = "nodes_missing_credentials"
        case subscriptionCount = "subscription_count"
        case subscriptionsRedacted = "subscriptions_redacted"
        case userRuleCount = "user_rule_count"
        case customGroupCount = "custom_group_count"
        case customRuleSetCount = "custom_rule_set_count"
    }

    public init(
        manualNodeCount: Int = 0,
        nodesMissingCredentials: Int = 0,
        subscriptionCount: Int = 0,
        subscriptionsRedacted: Int = 0,
        userRuleCount: Int = 0,
        customGroupCount: Int = 0,
        customRuleSetCount: Int = 0
    ) {
        self.manualNodeCount = manualNodeCount
        self.nodesMissingCredentials = nodesMissingCredentials
        self.subscriptionCount = subscriptionCount
        self.subscriptionsRedacted = subscriptionsRedacted
        self.userRuleCount = userRuleCount
        self.customGroupCount = customGroupCount
        self.customRuleSetCount = customRuleSetCount
    }
}

public struct CoreSSOTBackupValidationResult: Codable, Sendable, Equatable {
    public let valid: Bool
    public let schemaVersion: Int
    public let originalSchemaVersion: Int
    public let migrated: Bool
    public let redacted: Bool
    public let summary: CoreSSOTBackupSummary
    public let warnings: [String]
    public let backup: CoreSSOTConfigBackup

    enum CodingKeys: String, CodingKey {
        case valid
        case schemaVersion = "schema_version"
        case originalSchemaVersion = "original_schema_version"
        case migrated
        case redacted
        case summary
        case warnings
        case backup
    }

    public init(
        valid: Bool,
        schemaVersion: Int,
        originalSchemaVersion: Int,
        migrated: Bool,
        redacted: Bool,
        summary: CoreSSOTBackupSummary,
        warnings: [String],
        backup: CoreSSOTConfigBackup
    ) {
        self.valid = valid
        self.schemaVersion = schemaVersion
        self.originalSchemaVersion = originalSchemaVersion
        self.migrated = migrated
        self.redacted = redacted
        self.summary = summary
        self.warnings = warnings
        self.backup = backup
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        valid = try container.decode(Bool.self, forKey: .valid)
        schemaVersion = try container.decode(Int.self, forKey: .schemaVersion)
        originalSchemaVersion = try container.decodeIfPresent(Int.self, forKey: .originalSchemaVersion)
            ?? schemaVersion
        migrated = try container.decodeIfPresent(Bool.self, forKey: .migrated) ?? false
        redacted = try container.decodeIfPresent(Bool.self, forKey: .redacted) ?? true
        summary = try container.decode(CoreSSOTBackupSummary.self, forKey: .summary)
        warnings = try container.decodeIfPresent([String].self, forKey: .warnings) ?? []
        backup = try container.decode(CoreSSOTConfigBackup.self, forKey: .backup)
    }
}
