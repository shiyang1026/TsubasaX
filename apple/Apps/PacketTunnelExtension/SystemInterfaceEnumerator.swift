import Darwin
import Foundation

#if canImport(Libtsubasax)
import Libtsubasax

final class StringListIterator: NSObject, LibtsubasaxStringIteratorProtocol {
    private let values: [String]
    private var index = 0

    init(_ values: [String]) {
        self.values = values
    }

    func len() -> Int32 {
        Int32(min(values.count, Int(Int32.max)))
    }

    func hasNext() -> Bool {
        index < values.count
    }

    func next() -> String {
        guard index < values.count else { return "" }
        let value = values[index]
        index += 1
        return value
    }
}

final class NetworkInterfaceListIterator: NSObject, LibtsubasaxNetworkInterfaceIteratorProtocol {
    private let items: [LibtsubasaxNetworkInterface]
    private var index = 0

    init(_ items: [LibtsubasaxNetworkInterface]) {
        self.items = items
    }

    func hasNext() -> Bool {
        index < items.count
    }

    func next() -> LibtsubasaxNetworkInterface? {
        guard index < items.count else { return nil }
        let item = items[index]
        index += 1
        return item
    }
}

enum SystemInterfaceEnumerator {
    static func enumerate(expensiveInterfaceName: String?) -> [LibtsubasaxNetworkInterface] {
        var ifaddrPtr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddrPtr) == 0, let first = ifaddrPtr else {
            return []
        }
        defer { freeifaddrs(first) }

        var addressesByName: [String: [String]] = [:]
        var flagsByName: [String: Int32] = [:]
        var mtuByName: [String: Int32] = [:]

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let iface = current.pointee
            let name = String(cString: iface.ifa_name)
            cursor = iface.ifa_next

            if name.hasPrefix("utun") || name == "lo0" {
                continue
            }
            flagsByName[name] = Int32(bitPattern: iface.ifa_flags)
            if let dataPtr = iface.ifa_data, iface.ifa_addr?.pointee.sa_family == sa_family_t(AF_LINK) {
                let ifData = dataPtr.assumingMemoryBound(to: if_data.self).pointee
                mtuByName[name] = Int32(clamping: ifData.ifi_mtu)
            }
            if let cidr = formatAddressCIDR(addr: iface.ifa_addr, mask: iface.ifa_netmask) {
                addressesByName[name, default: []].append(cidr)
            }
        }

        var result: [LibtsubasaxNetworkInterface] = []
        for (name, flags) in flagsByName {
            let idx = Int32(clamping: if_nametoindex(name))
            guard idx > 0 else { continue }
            let item = LibtsubasaxNetworkInterface()
            item.index = idx
            item.name = name
            item.flags = flags
            item.mtu = mtuByName[name] ?? 1500
            item.addresses = StringListIterator(addressesByName[name] ?? [])
            item.type = classifyInterfaceType(name: name)
            item.metered = name == expensiveInterfaceName || name.hasPrefix("pdp_ip")
            result.append(item)
        }
        return result.sorted { $0.index < $1.index }
    }

    private static func classifyInterfaceType(name: String) -> Int32 {
        if name.hasPrefix("pdp_ip") {
            return LibtsubasaxInterfaceTypeCellular
        }
        if name.hasPrefix("en") {
            return LibtsubasaxInterfaceTypeWIFI
        }
        return LibtsubasaxInterfaceTypeOther
    }

    private static func formatAddressCIDR(
        addr: UnsafeMutablePointer<sockaddr>?,
        mask: UnsafeMutablePointer<sockaddr>?
    ) -> String? {
        guard let addr else { return nil }
        let family = Int32(addr.pointee.sa_family)
        if family == AF_INET {
            var sin = addr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { $0.pointee }
            var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            guard inet_ntop(AF_INET, &sin.sin_addr, &buf, socklen_t(INET_ADDRSTRLEN)) != nil else {
                return nil
            }
            let ip = decodeCStringBuffer(buf)
            let prefix = ipv4PrefixLength(mask: mask)
            return "\(ip)/\(prefix)"
        }
        if family == AF_INET6 {
            var sin6 = addr.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee }
            var buf = [CChar](repeating: 0, count: Int(INET6_ADDRSTRLEN))
            guard inet_ntop(AF_INET6, &sin6.sin6_addr, &buf, socklen_t(INET6_ADDRSTRLEN)) != nil else {
                return nil
            }
            let ip = decodeCStringBuffer(buf)
            let prefix = ipv6PrefixLength(mask: mask)
            return "\(ip)/\(prefix)"
        }
        return nil
    }

    private static func decodeCStringBuffer(_ buf: [CChar]) -> String {
        let len = buf.firstIndex(of: 0) ?? buf.count
        let bytes = buf.prefix(len).map { UInt8(bitPattern: $0) }
        return String(bytes: bytes, encoding: .utf8) ?? ""
    }

    private static func ipv4PrefixLength(mask: UnsafeMutablePointer<sockaddr>?) -> Int {
        guard let mask, Int32(mask.pointee.sa_family) == AF_INET else { return 32 }
        let raw = mask.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
            UInt32(bigEndian: $0.pointee.sin_addr.s_addr)
        }
        return raw.nonzeroBitCount
    }

    private static func ipv6PrefixLength(mask: UnsafeMutablePointer<sockaddr>?) -> Int {
        guard let mask, Int32(mask.pointee.sa_family) == AF_INET6 else { return 128 }
        var addr6 = mask.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { $0.pointee.sin6_addr }
        return withUnsafeBytes(of: &addr6) { bytes in
            bytes.reduce(0) { $0 + $1.nonzeroBitCount }
        }
    }
}
#endif
