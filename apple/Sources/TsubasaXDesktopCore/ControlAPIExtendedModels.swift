import Foundation

public struct DesktopRulesetSyncResponse: Codable, Sendable, Equatable {
    public let rulesets: [CoreRulesetRecord]
    public let errors: [String: String]

    public init(rulesets: [CoreRulesetRecord] = [], errors: [String: String] = [:]) {
        self.rulesets = rulesets
        self.errors = errors
    }

    public init(from decoder: any Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        rulesets = try container.decodeIfPresent([CoreRulesetRecord].self, forKey: .rulesets) ?? []
        errors = try container.decodeIfPresent([String: String].self, forKey: .errors) ?? [:]
    }
}
