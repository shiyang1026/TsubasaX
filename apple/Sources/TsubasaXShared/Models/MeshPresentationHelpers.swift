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
        "http://\(internalHostname):\(port)"
    }
}

public extension MeshInstanceView {
    func presenceState(for node: MeshNodeView) -> MeshNodePresenceState {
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
