import Foundation

public enum NodeSortOrder: String, Codable, Sendable, CaseIterable, Identifiable {
    case defaultOrder
    case latencyAscending
    case nameAscending

    public var id: String {
        rawValue
    }

    public var displayTitle: String {
        switch self {
        case .defaultOrder:
            return "默认顺序"
        case .latencyAscending:
            return "延迟从低到高"
        case .nameAscending:
            return "名称 A–Z"
        }
    }
}

public enum NodeFilterMode: String, Codable, Sendable, CaseIterable, Identifiable {
    case all
    case enabledOnly

    public var id: String {
        rawValue
    }

    public var displayTitle: String {
        switch self {
        case .all:
            return "全部节点"
        case .enabledOnly:
            return "仅已启用"
        }
    }
}

public enum OutboundDisplayName {
    public static func logicalTag(for tag: String) -> String {
        if tag.hasSuffix("::tsubasa") {
            return String(tag.dropLast("::tsubasa".count))
        }
        if tag.hasSuffix("::anytls") {
            return String(tag.dropLast("::anytls".count))
        }
        return tag
    }

    public static func displayName(for tag: String) -> String {
        let normalized = logicalTag(for: tag)
        switch normalized {
        case TsubasaXConstants.outboundDirect:
            return "直连"
        case TsubasaXConstants.outboundBlock:
            return "拦截"
        default:
            return normalized
        }
    }

    public static func ruleActionTitle(reject: Bool, outbound: String) -> String {
        reject ? "拦截" : displayName(for: outbound)
    }

    public static func groupTypeTitle(for rawType: String) -> String {
        switch rawType.lowercased() {
        case "selector":
            return "手动选择"
        case "urltest":
            return "自动测速"
        case "fallback":
            return "故障转移"
        case "loadbalance":
            return "负载均衡"
        default:
            return rawType
        }
    }

    public static func rulesetDisplayName(for tag: String) -> String {
        switch tag {
        case TsubasaXConstants.rulesetGeositeCN:
            return "国内域名（geosite-cn）"
        case TsubasaXConstants.rulesetGeoIPCN:
            return "国内 IP（geoip-cn）"
        case TsubasaXConstants.rulesetGeositeAI:
            return "AI 服务域名（geosite-ai）"
        default:
            return tag
        }
    }

    public static func rulesetOriginTitle(for origin: String) -> String {
        switch origin.lowercased() {
        case "bundled", "baseline":
            return "内置基线"
        case "remote":
            return "在线更新"
        case "rollback":
            return "已回滚"
        case "unavailable":
            return "待下载"
        default:
            return origin
        }
    }
}

public enum NodeQueryPlanner {
    public static func filterAndSort(
        nodes: [TsubasaNode],
        searchText: String,
        filter: NodeFilterMode,
        sort: NodeSortOrder,
        delays: [String: Int],
        subscriptionNames: [UUID: String] = [:]
    ) -> [TsubasaNode] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var filtered = nodes.filter { node in
            if filter == .enabledOnly, !node.enabled {
                return false
            }
            guard !needle.isEmpty else { return true }
            if node.name.localizedCaseInsensitiveContains(needle)
                || node.server.localizedCaseInsensitiveContains(needle)
            {
                return true
            }
            if let subID = node.subscriptionID,
               let subName = subscriptionNames[subID],
               subName.localizedCaseInsensitiveContains(needle)
            {
                return true
            }
            return false
        }

        switch sort {
        case .defaultOrder:
            return filtered
        case .nameAscending:
            filtered.sort {
                $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
            return filtered
        case .latencyAscending:
            filtered.sort { lhs, rhs in
                let lhsRank = latencySortKey(delays[lhs.name])
                let rhsRank = latencySortKey(delays[rhs.name])
                if lhsRank != rhsRank {
                    return lhsRank < rhsRank
                }
                return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
            }
            return filtered
        }
    }

    public static func filterConnections(
        _ connections: [ConnectionItem],
        searchText: String
    ) -> [ConnectionItem] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !needle.isEmpty else { return connections }
        return connections.filter { conn in
            conn.displayTarget.localizedCaseInsensitiveContains(needle)
                || conn.rule.localizedCaseInsensitiveContains(needle)
                || conn.primaryOutbound.localizedCaseInsensitiveContains(needle)
                || OutboundDisplayName.displayName(for: conn.primaryOutbound)
                .localizedCaseInsensitiveContains(needle)
        }
    }

    public static func filterLogs(
        _ logs: [TsubasaXLogEntry],
        levelFilter: String,
        searchText: String
    ) -> [TsubasaXLogEntry] {
        let needle = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        var result: [TsubasaXLogEntry] = []
        result.reserveCapacity(logs.count)
        for entry in logs.reversed() {
            guard matchesLogLevel(entry.level, filter: levelFilter) else { continue }
            if !needle.isEmpty {
                let matched = entry.message.localizedCaseInsensitiveContains(needle)
                    || entry.event.localizedCaseInsensitiveContains(needle)
                    || entry.component.localizedCaseInsensitiveContains(needle)
                guard matched else { continue }
            }
            result.append(entry)
        }
        return result
    }

    private static func matchesLogLevel(_ level: String, filter: String) -> Bool {
        switch filter {
        case "error":
            return level == "error" || level == "fatal"
        case "warn":
            return level == "warn" || level == "error" || level == "fatal"
        default:
            return true
        }
    }

    private static func latencySortKey(_ delay: Int?) -> (Int, Int) {
        guard let delay else {
            return (1, Int.max)
        }
        if delay > 0 {
            return (0, delay)
        }
        return (2, Int.max)
    }
}
