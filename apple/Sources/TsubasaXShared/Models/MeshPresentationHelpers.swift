import Foundation

public enum MeshNodePresenceState: Sendable, Equatable {
    case selfDevice
    case awaitingHandshake
    case online(rttMS: Int?, relayBy: String?, via: Bool)
    case offline
}

public enum MeshConnectivityDiagnostic: Sendable, Equatable {
    case needsDHT
    case suggestPublicAnchor
    case healthy
}

public extension MeshNodeView {
    var hasSyncedName: Bool {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return false }
        if !id.isEmpty, trimmed.caseInsensitiveCompare(id) == .orderedSame {
            return false
        }
        return true
    }

    var shortFingerprint: String {
        let source = !id.isEmpty ? id : name
        return String(source.prefix(8))
    }

    func displayTitle(language: AppLanguage = .zhCN) -> String {
        if hasSyncedName {
            return internalHostname
        }
        let prefix = AppStrings.text(.meshPendingDeviceName, language: language)
        return "\(prefix) (\(shortFingerprint))"
    }

    func displayAddressSubtitle(
        presence: MeshNodePresenceState,
        language: AppLanguage = .zhCN
    ) -> String {
        if !inside.isEmpty {
            return inside
        }
        if presence == .awaitingHandshake {
            return AppStrings.text(.meshAddressPendingHandshake, language: language)
        }
        return AppStrings.text(.meshAddressUnassigned, language: language)
    }

    func httpServiceURL(port: UInt16) -> String {
        "http://\(internalHostname):\(String(port))"
    }

    var deviceSymbolName: String {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower.contains("iphone") || lower.contains("phone") || lower.contains("android")
            || lower.contains("pixel")
        {
            return "iphone"
        }
        if lower.contains("ipad") || lower.contains("tablet") {
            return "ipad"
        }
        if lower.contains("macbook") || lower.contains("mbp") || lower.contains("mba")
            || lower.contains("laptop")
        {
            return "laptopcomputer"
        }
        if lower.contains("imac") || lower.contains("mini") || lower.contains("studio")
            || lower.contains("desktop") || lower.contains("mac")
        {
            return "desktopcomputer"
        }
        if lower.contains("server") || lower.contains("vps") || lower.contains("nas")
            || lower.contains("linux") || lower.contains("ubuntu") || lower.contains("debian")
            || !at.isEmpty || (isExitCapable && isRelayCapable)
        {
            return "server.rack"
        }
        if isExitCapable {
            return "server.rack"
        }
        return "network"
    }
}

public enum MeshServiceCategory: String, Sendable, Equatable, Hashable {
    case web
    case ssh
    case fileShare
    case systemDaemon
    case generic

    public var symbolName: String {
        switch self {
        case .web:
            return "globe"
        case .ssh:
            return "terminal"
        case .fileShare:
            return "folder"
        case .systemDaemon:
            return "gearshape"
        case .generic:
            return "network"
        }
    }

    var sortOrder: Int {
        switch self {
        case .web:
            return 0
        case .ssh:
            return 1
        case .fileShare:
            return 2
        case .generic:
            return 3
        case .systemDaemon:
            return 4
        }
    }
}

public struct MeshServicePresentation: Sendable, Equatable, Identifiable {
    public let thing: MeshNodeThing
    public let host: String
    public let category: MeshServiceCategory
    public let displayTitle: String
    public let subtitle: String?
    public let portLabel: String
    public let endpointAddress: String
    public let openableURL: URL?
    public let sshCommand: String?

    public var id: UInt16 {
        thing.port
    }

    public var isSystemDaemon: Bool {
        category == .systemDaemon
    }

    public var symbolName: String {
        category.symbolName
    }

    public init(thing: MeshNodeThing, host: String) {
        let trimmedHost = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedCategory = Self.classify(thing)
        let portString = String(thing.port)

        self.thing = thing
        self.host = trimmedHost
        category = resolvedCategory
        portLabel = Self.formatPort(thing.port)
        endpointAddress = Self.formatEndpoint(host: trimmedHost, port: thing.port)

        let trimmedTitle = thing.title.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedProgram = thing.program.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedSpeaks = thing.speaks.trimmingCharacters(in: .whitespacesAndNewlines)

        if !trimmedTitle.isEmpty {
            displayTitle = trimmedTitle
        } else if !trimmedProgram.isEmpty {
            displayTitle = trimmedProgram
        } else if !trimmedSpeaks.isEmpty {
            displayTitle = trimmedSpeaks.uppercased()
        } else {
            displayTitle = "端口 \(portString)"
        }

        var detailParts: [String] = []
        if !trimmedSpeaks.isEmpty, trimmedSpeaks.caseInsensitiveCompare(displayTitle) != .orderedSame {
            detailParts.append(trimmedSpeaks.uppercased())
        }
        if !trimmedProgram.isEmpty, trimmedProgram.caseInsensitiveCompare(displayTitle) != .orderedSame {
            detailParts.append(trimmedProgram)
        }
        subtitle = detailParts.isEmpty ? nil : detailParts.joined(separator: " · ")

        if resolvedCategory == .web, !trimmedHost.isEmpty {
            let isHTTPS = trimmedSpeaks.lowercased().contains("https")
                || thing.port == 443
                || thing.port == 8443
            let scheme = isHTTPS ? "https" : "http"
            let includePort = !((scheme == "http" && thing.port == 80) || (scheme == "https" && thing.port == 443))
            let urlString = includePort
                ? "\(scheme)://\(trimmedHost):\(portString)"
                : "\(scheme)://\(trimmedHost)"
            openableURL = URL(string: urlString)
        } else {
            openableURL = nil
        }

        if resolvedCategory == .ssh, !trimmedHost.isEmpty {
            sshCommand = thing.port == 22
                ? "ssh \(trimmedHost)"
                : "ssh -p \(portString) \(trimmedHost)"
        } else {
            sshCommand = nil
        }
    }

    public static func formatPort(_ port: UInt16) -> String {
        ":\(String(port))"
    }

    public static func formatEndpoint(host: String, port: UInt16) -> String {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        let portString = String(port)
        return trimmed.isEmpty ? ":\(portString)" : "\(trimmed):\(portString)"
    }

    public static func isSystemBackgroundDaemon(_ thing: MeshNodeThing) -> Bool {
        let programToken = normalizedProcessToken(thing.program)
        let titleToken = normalizedProcessToken(thing.title)
        let knownDaemons = [
            "controlcenter",
            "controlce",
            "rapportd",
            "airplayd",
            "airplayxpchelper",
            "sharingd",
            "mdnsresponder",
        ]
        for daemon in knownDaemons {
            if programToken == daemon || programToken.hasPrefix(daemon)
                || titleToken == daemon
            {
                return true
            }
        }
        return false
    }

    public static func classify(_ thing: MeshNodeThing) -> MeshServiceCategory {
        if isSystemBackgroundDaemon(thing) {
            return .systemDaemon
        }

        let speaks = thing.speaks.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let program = normalizedProcessToken(thing.program)
        let title = thing.title.trimmingCharacters(in: .whitespacesAndNewlines)

        if speaks.contains("ssh")
            || program == "sshd"
            || program == "ssh"
            || (thing.port == 22 && (speaks.isEmpty || speaks.contains("ssh")))
        {
            return .ssh
        }

        let fileShareProtocols = ["smb", "afp", "nfs", "ftp", "sftp", "webdav"]
        let fileSharePrograms = ["smbd", "afpd", "nfsd", "netatalk", "vsftpd", "proftpd"]
        let fileSharePorts: Set<UInt16> = [21, 445, 548, 2049]
        if fileShareProtocols.contains(where: { speaks.contains($0) })
            || fileSharePrograms.contains(program)
            || (fileSharePorts.contains(thing.port) && !speaks.contains("http"))
        {
            return .fileShare
        }

        let webPrograms = ["nginx", "caddy", "httpd", "apache2", "traefik", "haproxy"]
        let commonWebPorts: Set<UInt16> = [80, 443, 3000, 3010, 5173, 8000, 8080, 8081, 8096, 8443, 8888, 9000]
        if speaks.contains("http")
            || speaks.contains("web")
            || !title.isEmpty
            || webPrograms.contains(program)
            || (commonWebPorts.contains(thing.port) && speaks.isEmpty)
        {
            return .web
        }

        return .generic
    }

    public static func partition(
        _ things: [MeshNodeThing],
        host: String
    ) -> (primary: [MeshServicePresentation], systemDaemons: [MeshServicePresentation]) {
        let items = things.map { MeshServicePresentation(thing: $0, host: host) }
        let primary = items
            .filter { !$0.isSystemDaemon }
            .sorted { lhs, rhs in
                if lhs.category.sortOrder != rhs.category.sortOrder {
                    return lhs.category.sortOrder < rhs.category.sortOrder
                }
                return lhs.thing.port < rhs.thing.port
            }
        let systemDaemons = items
            .filter(\.isSystemDaemon)
            .sorted { $0.thing.port < $1.thing.port }
        return (primary, systemDaemons)
    }

    private static func normalizedProcessToken(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return "" }
        let lastComponent = trimmed.split(separator: "/").last.map(String.init) ?? trimmed
        return lastComponent
            .lowercased()
            .replacingOccurrences(of: " ", with: "")
    }
}

public extension MeshNodeThing {
    func presentation(host: String) -> MeshServicePresentation {
        MeshServicePresentation(thing: self, host: host)
    }
}

public extension MeshInstanceView {
    func presenceState(for node: MeshNodeView) -> MeshNodePresenceState {
        if node.isRevoked {
            return .offline
        }
        if node.id == selfID {
            return .selfDevice
        }
        if let link = linkFromSelf(to: node.id) {
            let rtt = Int(link.rttMS.rounded())
            let normalizedRelay = link.by?.trimmingCharacters(in: .whitespacesAndNewlines)
            return .online(
                rttMS: rtt > 0 ? rtt : nil,
                relayBy: normalizedRelay?.isEmpty == false ? normalizedRelay : nil,
                via: link.via
            )
        }
        if !inNetwork || !node.hasSyncedName || node.inside.isEmpty {
            return .awaitingHandshake
        }
        return .offline
    }

    func isNodeOnline(_ node: MeshNodeView) -> Bool {
        switch presenceState(for: node) {
        case .selfDevice, .online:
            return true
        case .awaitingHandshake, .offline:
            return false
        }
    }

    func pathSummary(for node: MeshNodeView, language: AppLanguage = .zhCN) -> String {
        switch presenceState(for: node) {
        case .selfDevice:
            return AppStrings.text(.meshStatusSelf, language: language)
        case .awaitingHandshake:
            return AppStrings.text(.meshStatusAwaitingHandshake, language: language)
        case .offline:
            return AppStrings.text(.meshStatusOffline, language: language)
        case let .online(rttMS, relayBy, via):
            let suffix = rttMS.map { " · \($0) ms" } ?? ""
            if let relayBy, !relayBy.isEmpty {
                switch language.resolvedCode {
                case "en":
                    return "Via \(relayBy)\(suffix)"
                case "ja":
                    return "\(relayBy) 経由\(suffix)"
                default:
                    return "经 \(relayBy) 中转\(suffix)"
                }
            }
            if via {
                switch language.resolvedCode {
                case "en":
                    return "Relayed\(suffix)"
                case "ja":
                    return "中継\(suffix)"
                default:
                    return "中转\(suffix)"
                }
            }
            switch language.resolvedCode {
            case "en":
                return "Direct\(suffix)"
            case "ja":
                return "直接\(suffix)"
            default:
                return "直连\(suffix)"
            }
        }
    }

    func roleSummary(for node: MeshNodeView) -> String {
        if node.id == selfID {
            return node.isAdminCapable ? "本机 · 管理员" : "本机"
        }
        if node.guest {
            return "临时访客"
        }
        if node.isAdminCapable, node.isExitCapable {
            return "管理员 · 可作出口"
        }
        if node.isAdminCapable {
            return "管理员"
        }
        if node.isExitCapable {
            return "可作出口"
        }
        return "普通设备"
    }

    func connectivityDiagnostic(enableDHT: Bool) -> MeshConnectivityDiagnostic {
        if selfNode?.isRevoked == true {
            return .healthy
        }
        guard !hasPublicAnchor else {
            return .healthy
        }
        let remotePeers = nodes.filter { $0.id != selfID && !$0.isRevoked }
        let hasOtherOrPending = !remotePeers.isEmpty || pendingPeerCount > 0 || !inNetwork
        if !enableDHT, hasOtherOrPending {
            return .needsDHT
        }
        let hasPendingOrOffline = !inNetwork
            || pendingPeerCount > 0
            || remotePeers.contains { !isNodeOnline($0) }
        if enableDHT, hasPendingOrOffline {
            return .suggestPublicAnchor
        }
        return .healthy
    }
}

public enum MeshServerGuideFormatter {
    public static func setupGuide(inviteLine: String, language: AppLanguage = .zhCN) -> String {
        let trimmed = inviteLine.trimmingCharacters(in: .whitespacesAndNewlines)
        switch language.resolvedCode {
        case "en":
            return """
            VPS Public Anchor Setup Guide:
            1. Allow UDP port 4433 (or your chosen port) in your VPS firewall / security group.
            2. Join the network and configure a fixed public address (-at <PUBLIC_IP:PORT>):
               tsubasax-node mesh join '\(trimmed)' -name <node-name>
               tsubasax-node mesh change <node-name> -at <PUBLIC_IP:4433>
            3. Once configured, this server serves as a stable public relay anchor for all devices.
            """
        case "ja":
            return """
            VPS 公開アンカー接続ガイド:
            1. VPS のファイアウォールで UDP 4433（または指定ポート）を許可します。
            2. ネットワークに参加し、固定グローバルアドレス（-at <公開IP:ポート>）を設定します:
               tsubasax-node mesh join '\(trimmed)' -name <node-name>
               tsubasax-node mesh change <node-name> -at <PUBLIC_IP:4433>
            3. 設定後、このサーバーは全デバイスの安定した公開中継アンカーとして機能します。
            """
        default:
            return """
            VPS 公网服务器节点接入指引：
            1. 在 VPS 防火墙与安全组中放行对应 UDP 端口（例如 UDP 4433）。
            2. 在服务器上执行以下两步加入网络并配置固定公网地址（-at <公网IP:端口>）：
               tsubasax-node mesh join '\(trimmed)' -name <node-name>
               tsubasax-node mesh change <node-name> -at <PUBLIC_IP:4433>
            3. 配置完成后，该服务器将为网内全部设备提供稳定的公网中转与发现锚点。
            """
        }
    }
}
