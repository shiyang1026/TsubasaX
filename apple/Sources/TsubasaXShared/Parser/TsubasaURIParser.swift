import Foundation

public struct ParsedTsubasaURI: Sendable, Equatable {
    public let name: String
    public let server: String
    public let password: String
    public let transport: String
    public let obfs: Bool
    public let obfsPrefix: String
    public let sni: String
    public let pin: String
    public let look: String
    public let hello: String
    public let ip: String
    public let via: String
    public let also: String

    public init(
        name: String,
        server: String,
        password: String,
        transport: String = "udp",
        obfs: Bool = false,
        obfsPrefix: String = "",
        sni: String = "",
        pin: String = "",
        look: String = "",
        hello: String = "",
        ip: String = "",
        via: String = "",
        also: String = ""
    ) {
        self.name = name
        self.server = server
        self.password = password
        self.transport = transport
        self.obfs = obfs
        self.obfsPrefix = obfsPrefix
        self.sni = sni
        self.pin = pin
        self.look = look
        self.hello = hello
        self.ip = ip
        self.via = via
        self.also = also
    }

    public func toNode(derivedPSK: String, derivedViaPSK: String = "", subscriptionID: UUID? = nil) -> TsubasaNode {
        let parsedAlso = also
            .split(separator: ",")
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        return TsubasaNode(
            name: name,
            server: server,
            derivedPSK: derivedPSK,
            derivedViaPSK: derivedViaPSK,
            transport: transport,
            obfs: obfs,
            obfsPrefix: obfsPrefix,
            sni: sni,
            pin: pin,
            look: look,
            hello: hello,
            ip: ip,
            also: parsedAlso,
            subscriptionID: subscriptionID,
            enabled: true
        )
    }
}

public enum TsubasaURIError: LocalizedError, Equatable {
    case emptyInput
    case controlCharacters
    case unsupportedScheme(String)
    case missingHostPort
    case invalidServerAddress(String)
    case missingPassword
    case unsupportedTransport(String)
    case incompatibleViaTransport(String)
    case unsupportedObfs(String)
    case invalidTLSPin
    case incompatibleLook(String)
    case unsupportedHello(String)
    case invalidAssignedIP(String)
    case bodyTooLarge
    case tooManyNodes
    case noNodesFound

    public var errorDescription: String? {
        switch self {
        case .emptyInput:
            return "tsubasa 链接不能为空"
        case .controlCharacters:
            return "tsubasa 链接包含非法控制字符"
        case let .unsupportedScheme(scheme):
            return "不支持的协议头：\(scheme)"
        case .missingHostPort:
            return "缺少服务器地址与端口"
        case let .invalidServerAddress(addr):
            return "无效的服务器地址：\(addr)"
        case .missingPassword:
            return "缺少节点密码"
        case let .unsupportedTransport(transport):
            return "不支持的传输类型：\(transport)"
        case let .incompatibleViaTransport(transport):
            return "中继链 via 不支持传输类型 \(transport)"
        case let .unsupportedObfs(obfs):
            return "不支持的混淆类型：\(obfs)"
        case .invalidTLSPin:
            return "TLS 指纹必须为 64 位 SHA-256 十六进制摘要"
        case let .incompatibleLook(reason):
            return "伪装参数冲突：\(reason)"
        case let .unsupportedHello(hello):
            return "不支持的握手指纹类型：\(hello)"
        case let .invalidAssignedIP(reason):
            return "节点分配的内网 IP 参数无效：\(reason)"
        case .bodyTooLarge:
            return "订阅内容超过 4 MiB 上限"
        case .tooManyNodes:
            return "订阅节点数超过 4096 上限"
        case .noNodesFound:
            return "订阅内容中未找到有效的 tsubasa:// 节点"
        }
    }
}

public enum TsubasaURIParser {
    public static let maxSubscriptionBytes = 4 * 1024 * 1024
    public static let maxSubscriptionNodes = 4096
    private static let logger = TsubasaXLogging.logger(category: "URIParser")

    private static let validTransports: Set<String> = [
        "udp",
        "tcp",
        "auto",
        "faketcp",
        "faketcp-auto",
    ]

    public static func parseURI(_ raw: String) throws -> ParsedTsubasaURI {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TsubasaURIError.emptyInput }
        if trimmed.contains("\r") || trimmed.contains("\n") || trimmed.contains("\0") {
            throw TsubasaURIError.controlCharacters
        }

        // Split fragment before URLComponents so unencoded UTF-8 or spaces in "#name" match Go url.Parse.
        let (uriWithoutFragment, rawFragment) = splitFragment(trimmed)
        guard let components = URLComponents(string: uriWithoutFragment) else {
            throw TsubasaURIError.invalidServerAddress("链接格式无效")
        }
        let scheme = (components.scheme ?? "").lowercased()
        guard scheme == "tsubasa" else {
            throw TsubasaURIError.unsupportedScheme(components.scheme ?? "")
        }

        let normalizedServer = try normalizeHostPort(components: components)
        let password = extractPassword(components: components)
        guard !password.isEmpty else { throw TsubasaURIError.missingPassword }

        let queryMap = buildQueryMap(components.queryItems)
        let transport = try resolveTransport(queryMap["transport"])
        let via = queryMap["via"] ?? ""
        if !via.isEmpty, transport == "tcp" || transport == "auto" {
            throw TsubasaURIError.incompatibleViaTransport(transport)
        }

        let (obfs, obfsPrefix) = try resolveObfs(queryMap["obfs"])
        let pin = try normalizeTLSPin(queryMap["pin"] ?? "")
        let sni = (queryMap["sni"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let look = (queryMap["look"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try validateLook(look: look, sni: sni, transport: transport, obfs: obfs, pin: pin)
        let rawHello = (queryMap["hello"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try validateHello(rawHello)
        let hello = look.isEmpty ? "" : rawHello
        let ip = try normalizeAssignedIP(queryMap["ip"] ?? "")
        if !ip.isEmpty {
            logger.debug("event=uri_ip_parsed server=\(normalizedServer, privacy: .public) ip=\(ip, privacy: .public)")
        }

        let decodedFragment = (rawFragment?.removingPercentEncoding ?? rawFragment ?? "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let name = decodedFragment.isEmpty ? normalizedServer : decodedFragment

        return ParsedTsubasaURI(
            name: name,
            server: normalizedServer,
            password: password,
            transport: transport,
            obfs: obfs,
            obfsPrefix: obfsPrefix,
            sni: sni,
            pin: pin,
            look: look,
            hello: hello,
            ip: ip,
            via: via
        )
    }

    public static func parseSubscription(_ data: Data) throws -> [ParsedTsubasaURI] {
        guard data.count <= maxSubscriptionBytes else {
            throw TsubasaURIError.bodyTooLarge
        }
        guard var text = String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
            !text.isEmpty
        else {
            throw TsubasaURIError.emptyInput
        }

        if !text.lowercased().contains("tsubasa://"), let decoded = decodeBase64Subscription(text) {
            text = decoded
        }

        var nodes: [ParsedTsubasaURI] = []
        for rawLine in text.split(whereSeparator: { $0 == "\n" || $0 == "\r" }) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if line.isEmpty || line.hasPrefix("#") {
                continue
            }
            if !line.lowercased().hasPrefix("tsubasa://") {
                continue
            }
            let parsed = try parseURI(line)
            nodes.append(parsed)
            if nodes.count > maxSubscriptionNodes {
                throw TsubasaURIError.tooManyNodes
            }
        }
        guard !nodes.isEmpty else {
            throw TsubasaURIError.noNodesFound
        }
        return nodes
    }

    public static func formatURI(_ item: ParsedTsubasaURI) -> String {
        var components = URLComponents()
        components.scheme = "tsubasa"
        components.user = item.password

        let (host, port) = splitHostPort(item.server)
        components.host = host.contains(":") ? "[\(host)]" : host
        components.port = port

        var query: [URLQueryItem] = []
        if !item.transport.isEmpty, item.transport != "udp" {
            query.append(URLQueryItem(name: "transport", value: item.transport))
        }
        if item.obfs {
            let normalizedPrefix = item.obfsPrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            query.append(URLQueryItem(name: "obfs", value: normalizedPrefix == "none" ? "random" : "tls"))
        }
        if !item.sni.isEmpty {
            query.append(URLQueryItem(name: "sni", value: item.sni))
        }
        if !item.pin.isEmpty {
            query.append(URLQueryItem(name: "pin", value: item.pin))
        }
        let normalizedLook = item.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedHello = item.hello.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if !normalizedLook.isEmpty {
            query.append(URLQueryItem(name: "look", value: normalizedLook))
            if normalizedHello == "browser" {
                query.append(URLQueryItem(name: "hello", value: "browser"))
            }
        }
        if !item.ip.isEmpty {
            query.append(URLQueryItem(name: "ip", value: item.ip))
        }
        if !item.via.isEmpty {
            query.append(URLQueryItem(name: "via", value: item.via))
        }
        if !query.isEmpty {
            components.queryItems = query
        }
        if !item.name.isEmpty {
            components.fragment = item.name
        }
        return components.string ?? ""
    }

    public static func validate(_ item: ParsedTsubasaURI) throws {
        _ = try normalizeHostPortStrict(item.server)
        guard !item.password.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            throw TsubasaURIError.missingPassword
        }
        let transport = try resolveTransport(item.transport)
        let via = item.via.trimmingCharacters(in: .whitespacesAndNewlines)
        if !via.isEmpty, transport == "tcp" || transport == "auto" {
            throw TsubasaURIError.incompatibleViaTransport(transport)
        }
        if item.obfs {
            let prefix = item.obfsPrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard prefix.isEmpty || prefix == "none" || prefix == "tls" else {
                throw TsubasaURIError.unsupportedObfs(item.obfsPrefix)
            }
        }
        let pin = try normalizeTLSPin(item.pin)
        let sni = item.sni.trimmingCharacters(in: .whitespacesAndNewlines)
        let look = item.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try validateLook(look: look, sni: sni, transport: transport, obfs: item.obfs, pin: pin)
        let hello = item.hello.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        try validateHello(hello)
        _ = try normalizeAssignedIP(item.ip)
    }

    public static func normalizeTLSPin(_ raw: String) throws -> String {
        var lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !lower.isEmpty else { return "" }
        if lower.hasPrefix("sha256:") {
            lower = String(lower.dropFirst("sha256:".count))
        } else if lower.hasPrefix("sha-256:") {
            lower = String(lower.dropFirst("sha-256:".count))
        }
        let compact = lower.replacingOccurrences(of: ":", with: "")
        guard compact.count == 64, compact.allSatisfy(\.isHexDigit) else {
            throw TsubasaURIError.invalidTLSPin
        }
        return compact
    }

    public static func normalizeHostPortStrict(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw TsubasaURIError.missingHostPort }
        let (host, port) = splitHostPort(trimmed)
        guard !host.isEmpty, let port, (1...65535).contains(port) else {
            let safeRaw = (raw.contains("@") || raw.contains("://")) ? "格式无效" : raw
            throw TsubasaURIError.invalidServerAddress(safeRaw)
        }
        if host.contains(":") {
            return "[\(host)]:\(port)"
        }
        return "\(host):\(port)"
    }
}

extension TsubasaURIParser {
    private static func normalizeHostPort(components: URLComponents) throws -> String {
        guard let rawHost = components.host?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawHost.isEmpty,
              let port = components.port,
              (1...65535).contains(port)
        else {
            throw TsubasaURIError.missingHostPort
        }
        let strippedHost = rawHost.trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
        if strippedHost.contains(":") {
            return "[\(strippedHost)]:\(port)"
        }
        return "\(strippedHost):\(port)"
    }

    private static func extractPassword(components: URLComponents) -> String {
        guard let user = components.user, !user.isEmpty else { return "" }
        if let pass = components.password {
            return "\(user):\(pass)"
        }
        return user
    }

    private static func buildQueryMap(_ items: [URLQueryItem]?) -> [String: String] {
        guard let items else { return [:] }
        var map: [String: String] = [:]
        for item in items where map[item.name] == nil {
            map[item.name] = item.value ?? ""
        }
        return map
    }

    private static func resolveTransport(_ raw: String?) throws -> String {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let value = lower.isEmpty ? "udp" : lower
        guard validTransports.contains(value) else {
            throw TsubasaURIError.unsupportedTransport(raw ?? "")
        }
        return value
    }

    private static func resolveObfs(_ raw: String?) throws -> (Bool, String) {
        let lower = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        switch lower {
        case "", "none", "false", "0":
            return (false, "")
        case "tls", "quic", "dtls":
            // Auto mode: plain on UDP (avoiding 17 03 03 fingerprint) and TLS record header on FakeTCP.
            return (true, "")
        case "random", "plain", "true", "1":
            return (true, "none")
        default:
            throw TsubasaURIError.unsupportedObfs(raw ?? "")
        }
    }

    private static func validateLook(
        look: String,
        sni: String,
        transport: String,
        obfs: Bool,
        pin: String
    ) throws {
        guard !look.isEmpty else { return }
        switch look {
        case "quic":
            guard !sni.isEmpty else { throw TsubasaURIError.incompatibleLook("look=quic 需要 sni") }
            guard ["udp", "auto", "faketcp-auto"].contains(transport) else {
                throw TsubasaURIError.incompatibleLook("look=quic 不兼容 \(transport)")
            }
        case "tls":
            guard !sni.isEmpty else { throw TsubasaURIError.incompatibleLook("look=tls 需要 sni") }
            guard transport == "faketcp" else {
                throw TsubasaURIError.incompatibleLook("look=tls 仅兼容 faketcp 传输，不支持 \(transport)")
            }
        default:
            throw TsubasaURIError.incompatibleLook("不支持 look=\(look)")
        }
        if obfs {
            throw TsubasaURIError.incompatibleLook("look=\(look) 不能与 obfs 同时启用")
        }
        if !pin.isEmpty {
            throw TsubasaURIError.incompatibleLook("look=\(look) 不能与 pin 同时启用")
        }
    }

    private static func validateHello(_ hello: String) throws {
        guard hello.isEmpty || hello == "browser" else {
            throw TsubasaURIError.unsupportedHello(hello)
        }
    }

    private static func splitFragment(_ raw: String) -> (String, String?) {
        guard let hashIdx = raw.firstIndex(of: "#") else {
            return (raw, nil)
        }
        return (String(raw[..<hashIdx]), String(raw[raw.index(after: hashIdx)...]))
    }

    private static func splitHostPort(_ server: String) -> (String, Int?) {
        let trimmed = server.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("["), let closeIdx = trimmed.firstIndex(of: "]") {
            let host = String(trimmed[trimmed.index(after: trimmed.startIndex)..<closeIdx])
            let after = trimmed[trimmed.index(after: closeIdx)...]
            if after.hasPrefix(":"), let port = Int(after.dropFirst()) {
                return (host, port)
            }
            return (host, nil)
        }
        guard let colonIdx = trimmed.lastIndex(of: ":") else {
            return (trimmed, nil)
        }
        let host = String(trimmed[..<colonIdx])
        // Bare IPv6 addresses without brackets have multiple colons and lack an explicit port.
        if host.contains(":") {
            return (trimmed, nil)
        }
        let port = Int(trimmed[trimmed.index(after: colonIdx)...])
        return (host, port)
    }

    private static func decodeBase64Subscription(_ raw: String) -> String? {
        let compact = raw.components(separatedBy: .whitespacesAndNewlines).joined()
        guard !compact.isEmpty else { return nil }
        let variants = [
            compact,
            compact.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/"),
        ]
        for candidate in variants {
            let padLen = (4 - (candidate.count % 4)) % 4
            let padded = candidate + String(repeating: "=", count: padLen)
            if let decoded = Data(base64Encoded: padded),
               let text = String(data: decoded, encoding: .utf8),
               text.lowercased().contains("tsubasa://")
            {
                return text
            }
        }
        return nil
    }
}
