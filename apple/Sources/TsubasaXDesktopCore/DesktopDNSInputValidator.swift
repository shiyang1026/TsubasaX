import Foundation

#if canImport(Darwin)
import Darwin
#endif

public enum DesktopDNSInputError: LocalizedError, Sendable, Equatable {
    case emptyServer
    case serverMustBeHost(String)
    case bootstrapMustBeIP(String)

    public var errorDescription: String? {
        switch self {
        case .emptyServer:
            return "DNS 服务器地址不能为空"
        case let .serverMustBeHost(raw):
            return "DNS 服务器需填写主机名或 IP（不含协议与路径）：\(raw)"
        case let .bootstrapMustBeIP(raw):
            return "Bootstrap 需填写 IPv4 或 IPv6 地址：\(raw)"
        }
    }
}

// Mirrors core/profile/profile.go: DNS servers are bare hosts (scheme and path are derived from the protocol)
// and the bootstrap resolver is rejected unless it parses as an IP literal.
public enum DesktopDNSInputValidator {
    public static func normalizeServerHost(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw DesktopDNSInputError.emptyServer
        }
        let forbidden = CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "/?#@"))
        guard trimmed.rangeOfCharacter(from: forbidden) == nil, !trimmed.contains("://") else {
            throw DesktopDNSInputError.serverMustBeHost(trimmed)
        }
        return trimmed
    }

    public static func normalizeBootstrapIP(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return ""
        }
        guard isIPLiteral(trimmed) else {
            throw DesktopDNSInputError.bootstrapMustBeIP(trimmed)
        }
        return trimmed
    }

    public static func isIPLiteral(_ value: String) -> Bool {
        var v4 = in_addr()
        if inet_pton(AF_INET, value, &v4) == 1 {
            return true
        }
        var v6 = in6_addr()
        return inet_pton(AF_INET6, value, &v6) == 1
    }
}
