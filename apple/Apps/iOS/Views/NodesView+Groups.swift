import SwiftUI
import TsubasaXShared

extension NodesView {
    func chainLabel(for group: GroupSnapshotInfo) -> String {
        let nowLogical = OutboundDisplayName.logicalTag(for: group.now)
        let nowDisplay = OutboundDisplayName.displayName(for: nowLogical)
        let resolvedLogical = OutboundDisplayName.logicalTag(for: appState.telemetry.resolvedDefaultNode)
        if group.tag == TsubasaXConstants.groupDefault,
           appState.isTunnelActive,
           !resolvedLogical.isEmpty,
           resolvedLogical != nowLogical
        {
            let resolved = OutboundDisplayName.displayName(for: resolvedLogical)
            return "\(nowDisplay) › \(resolved)"
        }
        return nowDisplay
    }

    func resolvedDelay(for group: GroupSnapshotInfo) -> Int? {
        let resolvedLogical = OutboundDisplayName.logicalTag(for: appState.telemetry.resolvedDefaultNode)
        if group.tag == TsubasaXConstants.groupDefault,
           !resolvedLogical.isEmpty,
           let delay = appState.telemetry.nodeDelays[appState.telemetry.resolvedDefaultNode]
           ?? appState.telemetry.nodeDelays[resolvedLogical]
        {
            return delay
        }
        let nowLogical = OutboundDisplayName.logicalTag(for: group.now)
        return appState.telemetry.nodeDelays[group.now] ?? appState.telemetry.nodeDelays[nowLogical]
    }

    var effectiveGroups: [GroupSnapshotInfo] {
        if appState.isTunnelActive, !appState.telemetry.groups.isEmpty {
            return appState.telemetry.groups
        }
        guard appState.config.hasActiveNodes else { return [] }
        let names = appState.config.activeNodes.map(\.name)
        let validTags = Set(names)
            .union([TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback, TsubasaXConstants.outboundDirect])
            .union(appState.config.customGroups.map(\.tag))
        let fallbackLead = names.first ?? ""
        var built: [GroupSnapshotInfo] = [
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupAuto,
                type: "urltest",
                displayType: OutboundDisplayName.groupTypeTitle(for: "urltest"),
                now: fallbackLead,
                all: names
            ),
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupFallback,
                type: "fallback",
                displayType: OutboundDisplayName.groupTypeTitle(for: "fallback"),
                now: fallbackLead,
                all: names
            ),
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupDefault,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[TsubasaXConstants.groupDefault] ?? TsubasaXConstants.groupAuto,
                all: [TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback] + names +
                    [TsubasaXConstants.outboundDirect]
            ),
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupAI,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[TsubasaXConstants.groupAI] ?? TsubasaXConstants.groupDefault,
                all: [TsubasaXConstants.groupDefault, TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback] +
                    names
            ),
            GroupSnapshotInfo(
                tag: TsubasaXConstants.groupDirectCN,
                type: "selector",
                displayType: "手动选择",
                now: appState.config.selectedMembers[TsubasaXConstants.groupDirectCN] ?? TsubasaXConstants
                    .outboundDirect,
                all: [TsubasaXConstants.outboundDirect, TsubasaXConstants.groupDefault]
            ),
        ]
        for grp in appState.config.customGroups {
            let filteredOutbounds = grp.outbounds.filter { $0 != grp.tag && validTags.contains($0) }
            guard !filteredOutbounds.isEmpty else { continue }
            let savedNow = appState.config.selectedMembers[grp.tag]
            let nowMember = (savedNow.flatMap { filteredOutbounds.contains($0) ? $0 : nil })
                ?? (grp.defaultMember.flatMap { filteredOutbounds.contains($0) ? $0 : nil })
                ?? filteredOutbounds.first
                ?? ""
            built.append(
                GroupSnapshotInfo(
                    tag: grp.tag,
                    type: grp.groupType.rawValue,
                    displayType: OutboundDisplayName.groupTypeTitle(for: grp.groupType.rawValue),
                    now: nowMember,
                    all: filteredOutbounds
                )
            )
        }
        return built
    }
}
