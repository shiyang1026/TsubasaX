import Foundation
import TsubasaXShared

public struct CoreSSOTCustomRuleSetInput: Codable, Sendable, Equatable {
    public let tag: String
    public let url: String
    public let format: String?
    public let outbound: String?
    public let reject: Bool?
    public let enabled: Bool?

    public init(
        tag: String,
        url: String,
        format: String? = nil,
        outbound: String? = nil,
        reject: Bool? = nil,
        enabled: Bool? = nil
    ) {
        self.tag = tag
        self.url = url
        self.format = format
        self.outbound = outbound
        self.reject = reject
        self.enabled = enabled
    }

    public init(config: CustomRuleSetConfig) {
        let trimmedFormat = config.format.rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
        self.init(
            tag: config.tag,
            url: config.url,
            format: trimmedFormat.isEmpty ? nil : trimmedFormat,
            outbound: config.reject ? nil : config.outbound,
            reject: config.reject ? true : nil,
            enabled: config.enabled
        )
    }

    public func toCustomRuleSetConfig() -> CustomRuleSetConfig {
        let isReject = reject ?? false
        let resolvedOutbound: String = if isReject {
            TsubasaXConstants.outboundBlock
        } else if let outbound, !outbound.isEmpty {
            outbound
        } else {
            TsubasaXConstants.groupDefault
        }
        return CustomRuleSetConfig(
            tag: tag,
            url: url,
            format: CustomRuleSetFormat(rawOrAuto: format ?? ""),
            outbound: resolvedOutbound,
            reject: isReject,
            enabled: enabled ?? true
        )
    }
}

public struct CoreSSOTRulesetSyncSource: Codable, Sendable, Equatable {
    public let tag: String
    public let url: String
    public let format: String?
    public let sha256: String?
    public let sha256URL: String?

    enum CodingKeys: String, CodingKey {
        case tag
        case url
        case format
        case sha256
        case sha256URL = "sha256_url"
    }

    public init(
        tag: String,
        url: String,
        format: String? = nil,
        sha256: String? = nil,
        sha256URL: String? = nil
    ) {
        self.tag = tag
        self.url = url
        self.format = format
        self.sha256 = sha256
        self.sha256URL = sha256URL
    }
}

public struct CoreSSOTRulesetSyncRequest: Codable, Sendable, Equatable {
    public let dir: String?
    public let includeBuiltin: Bool?
    public let customSources: [CoreSSOTRulesetSyncSource]?
    public let tags: [String]?

    enum CodingKeys: String, CodingKey {
        case dir
        case includeBuiltin = "include_builtin"
        case customSources = "custom_sources"
        case tags
    }

    public init(
        dir: String? = nil,
        includeBuiltin: Bool? = nil,
        customSources: [CoreSSOTRulesetSyncSource]? = nil,
        tags: [String]? = nil
    ) {
        self.dir = dir
        self.includeBuiltin = includeBuiltin
        self.customSources = customSources
        self.tags = tags
    }
}

public struct CoreSSOTRulesetSyncResponse: Codable, Sendable, Equatable {
    public let rulesets: [RulesetRecord]
    public let errors: [String: String]?

    public init(rulesets: [RulesetRecord] = [], errors: [String: String]? = nil) {
        self.rulesets = rulesets
        self.errors = errors
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rulesets = try container.decodeIfPresent([RulesetRecord].self, forKey: .rulesets) ?? []
        errors = try container.decodeIfPresent([String: String].self, forKey: .errors)
    }
}
