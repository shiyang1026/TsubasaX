import Foundation

public enum MeshNodeNameError: LocalizedError, Sendable, Equatable {
    case empty
    case tooLong(max: Int)
    case invalidCharacters
    case invalidHyphenBoundary

    public var errorDescription: String? {
        switch self {
        case .empty:
            return "设备名称不能为空"
        case let .tooLong(max):
            return "设备名称长度不能超过 \(max) 个字符"
        case .invalidCharacters:
            return "设备名称仅支持小写英文字母（a-z）、数字（0-9）和连字符（-）"
        case .invalidHyphenBoundary:
            return "设备名称不能以连字符（-）开头或结尾"
        }
    }
}

// Mirrors upstream tsubasa/mesh.GoodName: 1..63 ASCII bytes, [a-z0-9-], no leading or trailing '-'.
public enum MeshNodeNameValidator {
    public static let maxLength = 63

    public static func isValid(_ name: String) -> Bool {
        validate(name) == nil
    }

    public static func validate(_ raw: String) -> MeshNodeNameError? {
        let bytes = Array(raw.utf8)
        guard !bytes.isEmpty else { return .empty }
        guard bytes.count <= maxLength else { return .tooLong(max: maxLength) }
        for byte in bytes {
            let isLowerAlpha = byte >= 0x61 && byte <= 0x7A
            let isDigit = byte >= 0x30 && byte <= 0x39
            let isHyphen = byte == 0x2D
            if !isLowerAlpha, !isDigit, !isHyphen {
                return .invalidCharacters
            }
        }
        if bytes.first == 0x2D || bytes.last == 0x2D {
            return .invalidHyphenBoundary
        }
        return nil
    }

    public static func normalize(
        _ raw: String,
        fallback: String = "machine",
        stripFQDN: Bool = false
    ) -> String {
        var source = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if stripFQDN, let dotIndex = source.firstIndex(of: ".") {
            source = String(source[..<dotIndex])
        }

        let candidate = sanitizeToDNSLabel(source)
        if !candidate.isEmpty {
            return candidate
        }

        let safeFallback = sanitizeToDNSLabel(fallback.trimmingCharacters(in: .whitespacesAndNewlines))
        return safeFallback.isEmpty ? "machine" : safeFallback
    }

    public static func defaultDeviceName(
        from rawHost: String,
        fallback: String,
        stripFQDN: Bool = false
    ) -> String {
        let normalized = normalize(rawHost, fallback: fallback, stripFQDN: stripFQDN)
        if normalized == "localhost" {
            let safeFallback = sanitizeToDNSLabel(fallback.trimmingCharacters(in: .whitespacesAndNewlines))
            return safeFallback.isEmpty ? "machine" : safeFallback
        }
        return normalized
    }

    public static func defaultMacOSHostName() -> String {
        // ProcessInfo.hostName reads the local kernel hostname without blocking the main thread on DNS.
        let rawHost = ProcessInfo.processInfo.hostName
        return defaultDeviceName(from: rawHost, fallback: "mac", stripFQDN: true)
    }

    private static func sanitizeToDNSLabel(_ input: String) -> String {
        var out: [UInt8] = []
        out.reserveCapacity(min(input.utf8.count, maxLength))
        var lastWasHyphen = false

        for scalar in input.unicodeScalars {
            let value = scalar.value
            if value >= 0x41, value <= 0x5A {
                out.append(UInt8(value + 0x20))
                lastWasHyphen = false
            } else if (value >= 0x61 && value <= 0x7A) || (value >= 0x30 && value <= 0x39) {
                out.append(UInt8(value))
                lastWasHyphen = false
            } else if !lastWasHyphen, !out.isEmpty {
                out.append(0x2D)
                lastWasHyphen = true
            }
        }

        if out.count > maxLength {
            out = Array(out.prefix(maxLength))
        }
        while out.last == 0x2D {
            out.removeLast()
        }
        while out.first == 0x2D {
            out.removeFirst()
        }
        return String(bytes: out, encoding: .utf8) ?? ""
    }
}
