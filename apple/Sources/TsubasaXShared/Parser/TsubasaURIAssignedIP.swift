import Foundation

private let assignedIPLogger = TsubasaXLogging.logger(category: "URIParser")

public extension TsubasaURIParser {
    static func normalizeAssignedIP(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        if trimmed.contains(where: { $0.isWhitespace || $0.isNewline || $0 == "\0" }) {
            assignedIPLogger.warning("event=uri_ip_invalid reason=whitespace_or_control")
            throw TsubasaURIError.invalidAssignedIP("不能包含空白或控制字符")
        }
        let parts = trimmed.split(separator: ",", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 1 || parts.count == 2 else {
            assignedIPLogger.warning("event=uri_ip_invalid reason=too_many_entries")
            throw TsubasaURIError.invalidAssignedIP("仅支持 1~2 个 CIDR（至多各一个 IPv4 与 IPv6）")
        }
        var seenV4 = false
        var seenV6 = false
        for part in parts {
            if isValidIPv4CIDR(part) {
                guard !seenV4 else {
                    assignedIPLogger.warning("event=uri_ip_invalid reason=duplicate_ipv4_cidr")
                    throw TsubasaURIError.invalidAssignedIP("不能重复指定 IPv4 CIDR")
                }
                seenV4 = true
            } else if isValidIPv6CIDR(part) {
                guard !seenV6 else {
                    assignedIPLogger.warning("event=uri_ip_invalid reason=duplicate_ipv6_cidr")
                    throw TsubasaURIError.invalidAssignedIP("不能重复指定 IPv6 CIDR")
                }
                seenV6 = true
            } else {
                assignedIPLogger.warning("event=uri_ip_invalid reason=invalid_cidr")
                throw TsubasaURIError.invalidAssignedIP("必须为合法的 IPv4 或 IPv6 CIDR")
            }
        }
        return parts.joined(separator: ",")
    }

    private static func isValidIPv4CIDR(_ raw: String) -> Bool {
        let segs = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard segs.count == 2,
              let prefix = Int(segs[1]),
              (0...32).contains(prefix),
              IPv4CIDR.isIPv4Literal(String(segs[0]))
        else {
            return false
        }
        return true
    }

    private static func isValidIPv6CIDR(_ raw: String) -> Bool {
        let segs = raw.split(separator: "/", omittingEmptySubsequences: false)
        guard segs.count == 2,
              let prefix = Int(segs[1]),
              (0...128).contains(prefix),
              IPv4CIDR.isIPv6Literal(String(segs[0]))
        else {
            return false
        }
        return true
    }
}
