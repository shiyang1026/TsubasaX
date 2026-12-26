import Foundation

public enum CustomRuleSetFormat: String, Codable, Sendable, CaseIterable, Identifiable {
    case auto = ""
    case binary
    case source

    public var id: String {
        rawValue.isEmpty ? "auto" : rawValue
    }

    public init(rawOrAuto raw: String) {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "binary":
            self = .binary
        case "source":
            self = .source
        default:
            self = .auto
        }
    }

    public var displayTitle: String {
        switch self {
        case .auto:
            return "自动识别"
        case .binary:
            return "二进制 (.srs)"
        case .source:
            return "JSON 源码 (.json)"
        }
    }
}

public struct CustomRuleSetConfig: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var tag: String
    public var url: String
    public var format: CustomRuleSetFormat
    public var outbound: String
    public var reject: Bool
    public var enabled: Bool

    public init(
        id: UUID = UUID(),
        tag: String,
        url: String,
        format: CustomRuleSetFormat = .auto,
        outbound: String = TsubasaXConstants.groupDefault,
        reject: Bool = false,
        enabled: Bool = true
    ) {
        self.id = id
        self.tag = tag
        self.url = url
        self.format = format
        self.outbound = outbound
        self.reject = reject
        self.enabled = enabled
    }

    public static let builtinTags: Set<String> = [
        TsubasaXConstants.rulesetGeositeCN,
        TsubasaXConstants.rulesetGeoIPCN,
        TsubasaXConstants.rulesetGeositeAI,
    ]

    public static func isValidTag(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.hasPrefix("."),
              !trimmed.contains(".."),
              !builtinTags.contains(trimmed)
        else {
            return false
        }
        return trimmed.unicodeScalars.allSatisfy { scalar in
            let v = scalar.value
            return (v >= 0x30 && v <= 0x39)
                || (v >= 0x41 && v <= 0x5A)
                || (v >= 0x61 && v <= 0x7A)
                || v == 0x2E || v == 0x5F || v == 0x2D
        }
    }
}
