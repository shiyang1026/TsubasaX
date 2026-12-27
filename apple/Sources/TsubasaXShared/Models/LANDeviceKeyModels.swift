import Darwin
import Foundation
import Security

public struct LANDeviceKey: Codable, Sendable, Equatable, Identifiable {
    public let id: UUID
    public var name: String
    public var key: String
    public var enabled: Bool
    public var createdAt: Date

    public init(
        id: UUID = UUID(),
        name: String,
        key: String,
        enabled: Bool = true,
        createdAt: Date = Date()
    ) {
        self.id = id
        self.name = name
        self.key = key
        self.enabled = enabled
        self.createdAt = createdAt
    }

    public init(from decoder: any Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        name = try c.decode(String.self, forKey: .name)
        key = try c.decode(String.self, forKey: .key)
        enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
        createdAt = try c.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
    }
}

public enum LANDeviceKeyError: LocalizedError, Sendable {
    case randomGenerationFailed(OSStatus)
    case invalidDeviceName
    case duplicateDeviceName

    public var errorDescription: String? {
        switch self {
        case let .randomGenerationFailed(status):
            return "安全随机数生成失败（状态码 \(status)）"
        case .invalidDeviceName:
            return "设备名称不能为空，且不能包含换行或控制字符"
        case .duplicateDeviceName:
            return "已存在同名的局域网设备密钥"
        }
    }
}

public enum LANDeviceKeyGenerator {
    public static let keyPrefix = "txlan_"
    public static let minKeyLength = 16

    public static func generateKey() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        guard status == errSecSuccess else {
            throw LANDeviceKeyError.randomGenerationFailed(status)
        }
        let encoded = Data(bytes)
            .base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        return "\(keyPrefix)\(encoded)"
    }

    public static func normalizeDeviceName(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              !trimmed.contains(where: { $0.isNewline || $0 == "\0" })
        else {
            throw LANDeviceKeyError.invalidDeviceName
        }
        return trimmed
    }

    public static func proxyURI(
        scheme: String,
        host: String,
        port: UInt16,
        device: LANDeviceKey
    ) -> String {
        let cleanScheme = scheme.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let effectiveHost = cleanHost.isEmpty ? "127.0.0.1" : cleanHost
        let formattedHost = effectiveHost.contains(":") ? "[\(effectiveHost)]" : effectiveHost
        var allowed = CharacterSet.urlUserAllowed
        allowed.remove(charactersIn: ":@/?#")
        let encodedUser = device.name.addingPercentEncoding(withAllowedCharacters: allowed) ?? device.name
        let encodedKey = device.key.addingPercentEncoding(withAllowedCharacters: allowed) ?? device.key
        return "\(cleanScheme)://\(encodedUser):\(encodedKey)@\(formattedHost):\(port)"
    }

    public static func localLANIPv4Address() -> String? {
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }

        var fallback: String?
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            defer { cursor = current.pointee.ifa_next }
            let flags = Int32(current.pointee.ifa_flags)
            guard (flags & IFF_UP) != 0, (flags & IFF_LOOPBACK) == 0, let addr = current.pointee.ifa_addr,
                  addr.pointee.sa_family == UInt8(AF_INET) else { continue }
            var hostBuffer = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            let result = getnameinfo(
                addr,
                socklen_t(addr.pointee.sa_len),
                &hostBuffer,
                socklen_t(hostBuffer.count),
                nil,
                0,
                NI_NUMERICHOST
            )
            guard result == 0 else { continue }
            let ipBytes = hostBuffer.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }
            guard let ip = String(bytes: ipBytes, encoding: .utf8), !ip.hasPrefix("169.254.") else { continue }
            let name = String(cString: current.pointee.ifa_name)
            if name == "en0" || name == "en1" {
                return ip
            }
            if fallback == nil {
                fallback = ip
            }
        }
        return fallback
    }
}
