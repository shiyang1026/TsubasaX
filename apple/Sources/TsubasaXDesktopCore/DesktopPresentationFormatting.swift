import Foundation

// Binary (1024-base) traffic units with standard short labels: byte totals keep three significant
// digits (2.48 GB, 318 MB, 942 KB) while rates keep one decimal below 100 (12.8 MB/s, 3.2 MB/s).
public enum DesktopByteFormat {
    private static let units = ["B", "KB", "MB", "GB", "TB", "PB"]

    public static func bytes(_ value: UInt64) -> String {
        format(Double(value), suffix: "", maxDecimals: 2)
    }

    public static func rate(_ bytesPerSecond: Double) -> String {
        format(bytesPerSecond, suffix: "/s", maxDecimals: 1)
    }

    private static func format(_ raw: Double, suffix: String, maxDecimals: Int) -> String {
        var value = raw.isFinite ? max(0, raw) : 0
        var index = 0
        while value >= 1024, index < units.count - 1 {
            value /= 1024
            index += 1
        }
        if index == 0 {
            let roundedBytes = value.rounded()
            if roundedBytes < 1024 {
                return "\(Int(roundedBytes)) \(units[0])\(suffix)"
            }
            value = roundedBytes / 1024
            index = 1
        }
        var decimals = decimalsFor(value, maxDecimals: maxDecimals)
        let scale = pow(10.0, Double(decimals))
        let rounded = (value * scale).rounded() / scale
        if rounded >= 1024, index < units.count - 1 {
            value = rounded / 1024
            index += 1
            decimals = maxDecimals
        } else {
            value = rounded
            decimals = decimalsFor(value, maxDecimals: maxDecimals)
        }
        return String(format: "%.\(decimals)f %@%@", value, units[index], suffix)
    }

    private static func decimalsFor(_ value: Double, maxDecimals: Int) -> Int {
        let natural = value < 10 ? 2 : (value < 100 ? 1 : 0)
        return min(maxDecimals, natural)
    }
}

public enum DesktopElapsedFormat {
    public static func clock(seconds: Int) -> String {
        let total = max(0, seconds)
        return String(format: "%02d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
    }

    public static func compact(seconds: Int) -> String {
        let total = max(0, seconds)
        if total >= 3600 {
            return String(format: "%d:%02d:%02d", total / 3600, total % 3600 / 60, total % 60)
        }
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}

// sing-box log payloads look like `router: match …`, `outbound/tsubasa[Tokyo-01]: …`, or
// `[12345 12ms] router: …`; the leading tag becomes the module, anything else belongs to `app`.
public struct DesktopLogPayload: Equatable, Sendable {
    public let module: String
    public let message: String

    public init(_ raw: String) {
        let body = Self.stripConnectionPrefix(raw)
        guard let colon = body.range(of: ": ") else {
            self.init(module: "app", message: raw)
            return
        }
        let tag = body[..<colon.lowerBound]
        guard !tag.isEmpty, !tag.contains(where: \.isWhitespace) else {
            self.init(module: "app", message: raw)
            return
        }
        let withoutInstance = String(tag.prefix(while: { $0 != "[" }))
        let component = withoutInstance.split(separator: "/").last.map(String.init) ?? ""
        self.init(module: component.isEmpty ? "app" : component, message: String(body[colon.upperBound...]))
    }

    public init(module: String, message: String) {
        self.module = module
        self.message = message
    }

    private static func stripConnectionPrefix(_ raw: String) -> Substring {
        guard raw.hasPrefix("["),
              let close = raw.firstIndex(of: "]")
        else {
            return raw[...]
        }
        let afterClose = raw.index(after: close)
        guard afterClose < raw.endIndex, raw[afterClose] == " " else {
            return raw[...]
        }
        return raw[raw.index(after: afterClose)...]
    }
}

// Clash API reports the matched rule as `rule_set=geosite-ai`, `domain_suffix=github.com` or `final`.
public struct DesktopRuleMatch: Equatable, Sendable {
    public enum Kind: Equatable, Sendable {
        case fallback
        case ruleSet
        case matcher(String)
    }

    public let kind: Kind
    public let value: String

    public init(rule: String, payload: String) {
        let trimmed = rule.trimmingCharacters(in: .whitespaces)
        let parts = trimmed.split(separator: "=", maxSplits: 1).map(String.init)
        let key = parts.first?.lowercased() ?? ""
        let explicit = parts.count > 1 ? parts[1] : payload
        switch key {
        case "", "final", "match":
            kind = .fallback
            value = ""
        case "rule_set", "ruleset":
            kind = .ruleSet
            value = explicit.isEmpty ? trimmed : explicit
        default:
            kind = .matcher(key)
            value = explicit.isEmpty ? trimmed : explicit
        }
    }
}

// Clash API timestamps are RFC 3339 with nanosecond precision; ISO8601FormatStyle is a Sendable
// value type (no per-call formatter allocation) and parses up to millisecond fractions cleanly.
public enum ClashTimestamp {
    private static let fractionalStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: true)
    private static let plainStyle = Date.ISO8601FormatStyle(includingFractionalSeconds: false)

    public static func parse(_ raw: String) -> Date? {
        guard !raw.isEmpty else { return nil }
        if let date = try? fractionalStyle.parse(trimmedFraction(raw)) {
            return date
        }
        return try? plainStyle.parse(raw)
    }

    static func trimmedFraction(_ raw: String) -> String {
        guard let dot = raw.firstIndex(of: ".") else { return raw }
        let digitsStart = raw.index(after: dot)
        let digitsEnd = raw[digitsStart...].firstIndex(where: { !($0.isASCII && $0.isNumber) }) ?? raw.endIndex
        let digits = raw[digitsStart..<digitsEnd]
        guard digits.count > 3 else { return raw }
        return String(raw[..<digitsStart]) + digits.prefix(3) + raw[digitsEnd...]
    }
}

public enum DesktopServerAddress {
    // `host:443` -> `host`, `[2001:db8::1]:443` -> `2001:db8::1`; bare IPv6 literals stay intact.
    public static func host(of address: String) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespaces)
        if trimmed.hasPrefix("["), let close = trimmed.firstIndex(of: "]") {
            let inside = trimmed[trimmed.index(after: trimmed.startIndex)..<close]
            return inside.isEmpty ? trimmed : String(inside)
        }
        let colons = trimmed.count(where: { $0 == ":" })
        guard colons == 1, let colon = trimmed.lastIndex(of: ":") else { return trimmed }
        let hostPart = trimmed[..<colon]
        let port = trimmed[trimmed.index(after: colon)...]
        guard !hostPart.isEmpty, !port.isEmpty, port.allSatisfy({ $0.isASCII && $0.isNumber }) else {
            return trimmed
        }
        return String(hostPart)
    }
}
