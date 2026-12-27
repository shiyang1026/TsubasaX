import Foundation

public struct SelectorSwitchRequest: Codable, Sendable, Equatable {
    public let group: String
    public let target: String
    public let prewarm: Bool
    public let force: Bool
    public let timeoutMS: Int?

    enum CodingKeys: String, CodingKey {
        case group
        case target
        case prewarm
        case force
        case timeoutMS = "timeout_ms"
    }

    public init(
        group: String,
        target: String,
        prewarm: Bool = true,
        force: Bool = false,
        timeoutMS: Int? = 5000
    ) {
        self.group = group
        self.target = target
        self.prewarm = prewarm
        self.force = force
        self.timeoutMS = timeoutMS
    }
}

public struct SelectorSwitchResponse: Codable, Sendable, Equatable {
    public let switched: Bool
    public let previous: String
    public let target: String
    public let reason: String
    public let prewarmed: Bool

    public init(
        switched: Bool,
        previous: String = "",
        target: String = "",
        reason: String = "",
        prewarmed: Bool = false
    ) {
        self.switched = switched
        self.previous = previous
        self.target = target
        self.reason = reason
        self.prewarmed = prewarmed
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        switched = try c.decodeIfPresent(Bool.self, forKey: .switched) ?? false
        previous = try c.decodeIfPresent(String.self, forKey: .previous) ?? ""
        target = try c.decodeIfPresent(String.self, forKey: .target) ?? ""
        reason = try c.decodeIfPresent(String.self, forKey: .reason) ?? ""
        prewarmed = try c.decodeIfPresent(Bool.self, forKey: .prewarmed) ?? false
    }
}

public struct PendingForceSwitch: Identifiable, Sendable, Equatable {
    public let id = UUID()
    public let group: String
    public let target: String
    public let previous: String
    public let reason: String

    public init(group: String, target: String, previous: String = "", reason: String = "") {
        self.group = group
        self.target = target
        self.previous = previous
        self.reason = reason
    }
}
