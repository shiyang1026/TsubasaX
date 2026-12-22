import Darwin
import Foundation

public struct IPv4CIDR: Sendable, Equatable, Hashable {
    public let network: UInt32
    public let prefixLength: Int

    public init(network: UInt32, prefixLength: Int) {
        let clamped = max(0, min(32, prefixLength))
        let mask: UInt32 = clamped == 0 ? 0 : (~UInt32(0) << UInt32(32 - clamped))
        self.network = network & mask
        self.prefixLength = clamped
    }

    public var addressString: String {
        Self.formatIPv4(network)
    }

    public var subnetMaskString: String {
        Self.prefixToMask(prefixLength)
    }

    public static func parse(_ raw: String) -> IPv4CIDR? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/")
        guard parts.count == 1 || parts.count == 2,
              let ip = parseIPv4(String(parts[0]))
        else {
            return nil
        }
        let prefix: Int
        if parts.count == 2 {
            guard let parsed = Int(parts[1]), (0...32).contains(parsed) else { return nil }
            prefix = parsed
        } else {
            prefix = 32
        }
        return IPv4CIDR(network: ip, prefixLength: prefix)
    }

    public static func parseIPv4(_ raw: String) -> UInt32? {
        var addr = in_addr()
        let ok = raw.withCString { inet_pton(AF_INET, $0, &addr) == 1 }
        guard ok else { return nil }
        return UInt32(bigEndian: addr.s_addr)
    }

    public static func isIPv4Literal(_ raw: String) -> Bool {
        parseIPv4(raw) != nil
    }

    public static func isIPv6Literal(_ raw: String) -> Bool {
        var addr = in6_addr()
        return raw.withCString { inet_pton(AF_INET6, $0, &addr) == 1 }
    }

    public static func isValidCIDR(_ raw: String) -> Bool {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/")
        guard parts.count == 2, let prefix = Int(parts[1]) else { return false }
        let ipPart = String(parts[0])
        if isIPv4Literal(ipPart) {
            return (0...32).contains(prefix)
        }
        if isIPv6Literal(ipPart) {
            return (0...128).contains(prefix)
        }
        return false
    }

    public static func prefixToMask(_ prefix: Int) -> String {
        let clamped = max(0, min(32, prefix))
        let mask: UInt32 = clamped == 0 ? 0 : (~UInt32(0) << UInt32(32 - clamped))
        return formatIPv4(mask)
    }

    public static func formatIPv4(_ value: UInt32) -> String {
        "\((value >> 24) & 0xFF).\((value >> 16) & 0xFF).\((value >> 8) & 0xFF).\(value & 0xFF)"
    }
}

public enum IPv4RoutePlanner {
    public static let standardPrivateSubnets: [IPv4CIDR] = [
        IPv4CIDR(network: 0x7F00_0000, prefixLength: 8), // 127.0.0.0/8
        IPv4CIDR(network: 0x0A00_0000, prefixLength: 8), // 10.0.0.0/8
        IPv4CIDR(network: 0xA9FE_0000, prefixLength: 16), // 169.254.0.0/16
        IPv4CIDR(network: 0xAC10_0000, prefixLength: 12), // 172.16.0.0/12
        IPv4CIDR(network: 0xC0A8_0000, prefixLength: 16), // 192.168.0.0/16
    ]

    // Subtracts `excluded` from `base` so NEIPv4Settings never holds overlapping included and excluded routes
    // (critical on 10.x.x.x / 172.16.x.x campus and enterprise Wi-Fi networks).
    public static func subtract(base: IPv4CIDR, removing excluded: IPv4CIDR) -> [IPv4CIDR] {
        let baseMask: UInt32 = base.prefixLength == 0 ? 0 : (~UInt32(0) << UInt32(32 - base.prefixLength))
        let excludedMask: UInt32 = excluded.prefixLength == 0 ? 0 : (~UInt32(0) << UInt32(32 - excluded.prefixLength))

        if excluded.prefixLength <= base.prefixLength {
            return (base.network & excludedMask) == excluded.network ? [] : [base]
        }
        guard (excluded.network & baseMask) == base.network else {
            return [base]
        }

        var result: [IPv4CIDR] = []
        var cursor = base.network
        for bitIndex in base.prefixLength..<excluded.prefixLength {
            let bit: UInt32 = 1 << UInt32(31 - bitIndex)
            let exclBit = excluded.network & bit
            let sibling = cursor | (exclBit == 0 ? bit : 0)
            result.append(IPv4CIDR(network: sibling, prefixLength: bitIndex + 1))
            cursor |= exclBit
        }
        return result
    }

    public static func excludedPrivateRoutes(excludingTunSubnets tunSubnets: [IPv4CIDR]) -> [IPv4CIDR] {
        var current = standardPrivateSubnets
        for tun in tunSubnets {
            var next: [IPv4CIDR] = []
            for block in current {
                next.append(contentsOf: subtract(base: block, removing: tun))
            }
            current = next
        }
        return current
    }
}
