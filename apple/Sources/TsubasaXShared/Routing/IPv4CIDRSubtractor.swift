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

    public var isLoopback: Bool {
        prefixLength >= 8 && (network & 0xFF00_0000) == 0x7F00_0000
    }

    public static func parse(_ raw: String) -> IPv4CIDR? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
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
        let parts = trimmed.split(separator: "/", omittingEmptySubsequences: false)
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
    // Omit 127.0.0.0/8 because Darwin NESMVPNSession rejects loopback routes in NEIPv4Settings.excludedRoutes.
    public static let meshInternalSubnet = IPv4CIDR(network: 0x0A00_0000, prefixLength: 8) // 10.0.0.0/8

    public static let standardPrivateSubnets: [IPv4CIDR] = [
        meshInternalSubnet,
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

    public static func excludedPrivateRoutes(
        excludingTunSubnets tunSubnets: [IPv4CIDR],
        includeMeshSubnet: Bool = false
    ) -> [IPv4CIDR] {
        // Mesh node inside IPs live in 10.0.0.0/8; when mesh is enabled, let 10.0.0.0/8 enter utun
        // so sing-box routes mesh peers via preferred_by and non-mesh LAN peers via ip_is_private -> direct.
        var current = includeMeshSubnet
            ? standardPrivateSubnets.filter { $0 != meshInternalSubnet }
            : standardPrivateSubnets
        for tun in tunSubnets {
            var next: [IPv4CIDR] = []
            for block in current {
                next.append(contentsOf: subtract(base: block, removing: tun))
            }
            current = next
        }
        return current
    }

    public static let loopbackSubnet = IPv4CIDR(network: 0x7F00_0000, prefixLength: 8)

    public static func sanitizeExcludedRoutes(_ routes: [IPv4CIDR]) -> [IPv4CIDR] {
        var seen = Set<IPv4CIDR>()
        var result: [IPv4CIDR] = []
        result.reserveCapacity(routes.count)
        for route in routes {
            // Subtract 127.0.0.0/8 so loopback subnets drop completely and supernets carve out loopback cleanly.
            for piece in subtract(base: route, removing: loopbackSubnet) {
                guard seen.insert(piece).inserted else { continue }
                result.append(piece)
            }
        }
        return result
    }
}

public struct IPv6RouteSpec: Sendable, Equatable, Hashable {
    public let address: String
    public let prefixLength: Int
    public let isLoopback: Bool

    public init?(address: String, prefixLength: Int) {
        guard (0...128).contains(prefixLength) else { return nil }
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        var raw = in6_addr()
        guard trimmed.withCString({ inet_pton(AF_INET6, $0, &raw) == 1 }) else {
            return nil
        }
        var masked = Self.maskAddress(raw, prefixLength: prefixLength)
        let maskedBytes = withUnsafeBytes(of: masked) { Array($0) }
        var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
        guard inet_ntop(AF_INET6, &masked, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
            return nil
        }
        let length = buf.firstIndex(of: 0) ?? buf.count
        let bytes = buf.prefix(length).map { UInt8(bitPattern: $0) }
        guard let canonical = String(bytes: bytes, encoding: .utf8), !canonical.isEmpty else {
            return nil
        }
        self.address = canonical
        self.prefixLength = prefixLength
        isLoopback = Self.detectLoopback(maskedBytes: maskedBytes, prefixLength: prefixLength)
    }

    private static func detectLoopback(maskedBytes: [UInt8], prefixLength: Int) -> Bool {
        guard maskedBytes.count == 16 else { return false }
        let leadingZero15 = maskedBytes[0..<15].allSatisfy { $0 == 0 }
        // Standard ::1/128 loopback and ::/127 (whose only addresses are :: and ::1).
        if prefixLength == 128, leadingZero15, maskedBytes[15] == 1 {
            return true
        }
        if prefixLength == 127, leadingZero15, maskedBytes[15] == 0 {
            return true
        }
        // IPv4-mapped IPv6 loopback (::ffff:127.0.0.0/104 and sub-prefixes such as ::ffff:127.0.0.1/128).
        if prefixLength >= 104,
           maskedBytes[0..<10].allSatisfy({ $0 == 0 }),
           maskedBytes[10] == 0xFF,
           maskedBytes[11] == 0xFF,
           maskedBytes[12] == 0x7F
        {
            return true
        }
        return false
    }

    private static func maskAddress(_ addr: in6_addr, prefixLength: Int) -> in6_addr {
        var bytes = withUnsafeBytes(of: addr) { Array($0) }
        var remaining = prefixLength
        for idx in bytes.indices {
            if remaining >= 8 {
                remaining -= 8
            } else if remaining > 0 {
                let keepMask = UInt8(0xFF) << UInt8(8 - remaining)
                bytes[idx] &= keepMask
                remaining = 0
            } else {
                bytes[idx] = 0
            }
        }
        var result = in6_addr()
        withUnsafeMutableBytes(of: &result) { dest in
            dest.copyBytes(from: bytes)
        }
        return result
    }
}

public enum IPv6RoutePlanner {
    // Exclude link-local fe80::/10 without ::1/128, which Darwin NESMVPNSession rejects as loopback.
    public static let defaultDisabledIPv6ExcludedRoutes: [IPv6RouteSpec] = [
        IPv6RouteSpec(address: "fe80::", prefixLength: 10),
    ].compactMap(\.self)

    public static func sanitizeExcludedRoutes(_ routes: [IPv6RouteSpec]) -> [IPv6RouteSpec] {
        var seen = Set<IPv6RouteSpec>()
        var result: [IPv6RouteSpec] = []
        result.reserveCapacity(routes.count)
        for route in routes {
            guard !route.isLoopback, seen.insert(route).inserted else { continue }
            result.append(route)
        }
        return result
    }
}
