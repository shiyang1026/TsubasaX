import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct OverviewQuickOutboundCard: View {
    let appState: MacAppState

    var body: some View {
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                MacCardHeader("快捷出口") {
                    MacLinkButton(title: "全部策略", fontSize: 11.5, chevronSize: 9.5) {
                        appState.activeTab = .policies
                    }
                }
                VStack(spacing: 4) {
                    QuickOutboundRow(tag: TsubasaXConstants.groupDefault, appState: appState)
                    QuickOutboundRow(tag: TsubasaXConstants.groupAI, appState: appState)
                    QuickOutboundRow(tag: TsubasaXConstants.groupDirectCN, appState: appState)
                }
            }
        }
    }
}

private struct QuickOutboundRow: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isHovered = false
    let tag: String
    let appState: MacAppState

    var body: some View {
        let group = appState.groups.first(where: { $0.tag == tag })
        let members = group?.all ?? MacOutboundNaming.defaultMembers(
            for: tag,
            activeNodes: appState.config.activeNodes
        )
        let selected = group?.now
            ?? appState.config.selectedMembers[tag]
            ?? members.first
            ?? TsubasaXConstants.outboundDirect
        let delayMS = MacOutboundNaming.delay(for: selected, groupTag: tag, appState: appState)
        let refreshTarget = MacOutboundNaming.delayRefreshTarget(for: selected, appState: appState)
        let isTesting = isRefreshing(refreshTarget)

        HStack(spacing: 8) {
            Text(tag)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)

            Spacer(minLength: 8)

            Menu {
                ForEach(members, id: \.self) { member in
                    Button {
                        Task { await appState.selectGroupMember(groupTag: tag, memberTag: member) }
                    } label: {
                        if member == selected {
                            Label(MacOutboundNaming.display(member), systemImage: "checkmark")
                        } else {
                            Text(MacOutboundNaming.display(member))
                        }
                    }
                }
            } label: {
                MacPopupChip(title: MacOutboundNaming.chain(selected, groups: appState.groups))
            }
            .menuStyle(.button)
            .buttonStyle(.plain)
            .menuIndicator(.hidden)
            .fixedSize()

            MacSemanticLatencyPill(
                member: selected,
                delayMS: delayMS,
                isTesting: isTesting,
                directTitle: "直连",
                compact: true,
                onTap: refreshAction(refreshTarget)
            )
            .frame(minWidth: 64, alignment: .trailing)
        }
        .padding(.horizontal, 6)
        .frame(height: 28)
        .background(
            isHovered ? MacPalette.insetFill(scheme) : .clear,
            in: RoundedRectangle(cornerRadius: 7, style: .continuous)
        )
        .onHover { isHovered = $0 }
    }

    private func isRefreshing(_ target: MacDelayRefreshTarget?) -> Bool {
        switch target {
        case let .singleNode(name):
            return appState.testingNodes.contains(name)
        case .allNodes:
            return appState.isTestingAllNodes || !appState.testingNodes.isEmpty
        case nil:
            return false
        }
    }

    private func refreshAction(_ target: MacDelayRefreshTarget?) -> (@MainActor () -> Void)? {
        guard let target else { return nil }
        let state = appState
        switch target {
        case let .singleNode(name):
            return { Task { @MainActor in await state.testSingleNodeDelay(name: name) } }
        case .allNodes:
            return { Task { @MainActor in await state.testAllNodesDelay() } }
        }
    }
}

struct OverviewLocalAccessCard: View {
    @Environment(\.colorScheme) private var scheme
    @State private var isExportHovered = false
    let appState: MacAppState

    var body: some View {
        let shellTag = appState.config.settings.desktopPreferences.shellExportFormat == .fish ? "fish" : "zsh"
        let allowLAN = appState.config.settings.desktopNetwork.allowLAN
        let isPrivileged = appState.helperMode == .privilegedDaemon
        let modeTitle = isPrivileged ? "系统特权服务" : "用户态零提权"
        let mixedAddr = formattedMixedAddr

        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 10) {
                MacCardHeader("本地接入") {
                    TsubasaXStatusPill(
                        allowLAN ? "允许局域网" : "仅本机",
                        symbol: allowLAN ? "network" : "lock.laptopcomputer",
                        tint: allowLAN ? MacPalette.brand(scheme) : MacPalette.secondaryText(scheme)
                    )
                }

                VStack(spacing: 4) {
                    accessRow("混合端口（HTTP / SOCKS5）") {
                        HStack(spacing: 4) {
                            Text(verbatim: mixedAddr)
                                .font(.system(size: 12, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MacPalette.primaryText(scheme))
                                .textSelection(.enabled)
                            MacSoftCopyButton(help: "复制本地监听地址") {
                                appState.copyText(mixedAddr, toastMessage: "已复制本地监听地址")
                            }
                        }
                    }

                    accessRow("终端代理命令") {
                        Button {
                            appState.copyShellExportCommand()
                        } label: {
                            HStack(spacing: 5) {
                                Image(systemName: "terminal")
                                    .font(.system(size: 10.5, weight: .medium))
                                Text("复制 export（\(shellTag)）")
                                    .font(.system(size: 11.5, weight: .medium))
                            }
                            .foregroundStyle(MacPalette.primaryText(scheme))
                            .padding(.horizontal, 9)
                            .frame(height: 24)
                            .background(
                                isExportHovered ? MacPalette.subtleFill(scheme) : MacPalette.insetFill(scheme),
                                in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .strokeBorder(MacPalette.separator(scheme), lineWidth: 0.6)
                            )
                            .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        }
                        .buttonStyle(.plain)
                        .onHover { isExportHovered = $0 }
                        .help("复制代理环境变量 (⌘⇧C)")
                    }

                    accessRow("后台模式") {
                        HStack(spacing: 4) {
                            Image(systemName: isPrivileged ? "checkmark.shield" : "person.crop.circle")
                                .font(.system(size: 10.5))
                                .foregroundStyle(
                                    isPrivileged ? MacPalette.connected(scheme) : MacPalette.secondaryText(scheme)
                                )
                            Text(modeTitle)
                                .font(.system(size: 12, weight: .medium))
                                .foregroundStyle(MacPalette.secondaryText(scheme))
                        }
                    }
                }
            }
        }
    }

    private var formattedMixedAddr: String {
        let raw = appState.resolvedMixedAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let colon = raw.lastIndex(of: ":") else { return raw }
        let host = String(raw[..<colon])
        let port = String(raw[raw.index(after: colon)...])
        return MacPortDisplay.formatEndpoint(host: host, port: port)
    }

    private func accessRow(_ title: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack(spacing: 8) {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
                .lineLimit(1)
            Spacer(minLength: 8)
            trailing()
        }
        .frame(height: 28)
    }
}

struct MacLastSessionCard: View {
    @Environment(\.colorScheme) private var scheme
    let summary: LastSessionSummary

    var body: some View {
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                MacCardHeader("上次会话") {
                    Text(summary.endedAt, format: .dateTime.month().day().hour().minute())
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }
                Grid(alignment: .topLeading, horizontalSpacing: 10, verticalSpacing: 10) {
                    GridRow {
                        metricTile(
                            title: "会话时长",
                            value: durationText,
                            symbol: "clock",
                            tint: MacPalette.brand(scheme)
                        )
                        metricTile(
                            title: "总下载",
                            value: DesktopByteFormat.bytes(summary.downloadBytes),
                            symbol: "arrow.down.circle",
                            tint: MacPalette.downloadChart(scheme)
                        )
                        metricTile(
                            title: "总上传",
                            value: DesktopByteFormat.bytes(summary.uploadBytes),
                            symbol: "arrow.up.circle",
                            tint: MacPalette.uploadChart(scheme)
                        )
                        metricTile(
                            title: "峰值连接",
                            value: String(summary.peakConnections),
                            symbol: "point.3.connected.trianglepath.dotted",
                            tint: MacPalette.connected(scheme)
                        )
                    }
                }
            }
        }
    }

    private var durationText: String {
        DesktopElapsedFormat.clock(seconds: Int(summary.endedAt.timeIntervalSince(summary.startedAt)))
    }

    private func metricTile(title: String, value: String, symbol: String, tint: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 4) {
                Image(systemName: symbol)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(tint)
                Text(title)
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(MacPalette.secondaryText(scheme))
                    .lineLimit(1)
            }
            Text(verbatim: value)
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
                .lineLimit(1)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .background(MacPalette.insetFill(scheme), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(MacPalette.separator(scheme).opacity(0.7), lineWidth: 0.5)
        )
    }
}

enum MacDelayRefreshTarget: Equatable {
    case singleNode(String)
    case allNodes
}

enum MacOutboundNaming {
    @MainActor
    static func delayRefreshTarget(for member: String, appState: MacAppState) -> MacDelayRefreshTarget? {
        let activeNames = Set(appState.config.activeNodes.map(\.name))
        guard !activeNames.isEmpty else { return nil }

        var current = member
        var visited: Set<String> = [current]

        while true {
            if isDirect(current) {
                return nil
            }
            let logical = OutboundDisplayName.logicalTag(for: current)
            if activeNames.contains(logical) {
                return .singleNode(logical)
            }
            if current == TsubasaXConstants.groupAuto || current == TsubasaXConstants.groupFallback {
                return .allNodes
            }
            if let nested = appState.groups.first(where: { $0.tag == current }) {
                if nested.type.lowercased() != "selector" {
                    return .allNodes
                }
                if nested.now.isEmpty || !visited.insert(nested.now).inserted {
                    return .allNodes
                }
                current = nested.now
                continue
            }
            if let saved = appState.config.selectedMembers[current],
               !saved.isEmpty,
               visited.insert(saved).inserted
            {
                current = saved
                continue
            }
            let fallbackNext: String? = switch current {
            case TsubasaXConstants.groupDefault: TsubasaXConstants.groupAuto
            case TsubasaXConstants.groupAI: TsubasaXConstants.groupDefault
            case TsubasaXConstants.groupDirectCN: TsubasaXConstants.outboundDirect
            default: nil
            }
            if let next = fallbackNext, visited.insert(next).inserted {
                current = next
                continue
            }
            return nil
        }
    }

    static func isDirect(_ tag: String) -> Bool {
        let normalized = OutboundDisplayName.logicalTag(for: tag)
        return normalized == TsubasaXConstants.outboundDirect || normalized == "direct"
    }

    static func display(_ tag: String) -> String {
        let normalized = OutboundDisplayName.logicalTag(for: tag)
        return normalized == "direct" ? "Direct" : normalized
    }

    static func deduplicated(_ items: [String]) -> [String] {
        var seen = Set<String>()
        return items.filter { seen.insert($0).inserted }
    }

    static func defaultMembers(for tag: String, activeNodes: [TsubasaNode]) -> [String] {
        let nodes = activeNodes.map(\.name)
        let raw: [String] = switch tag {
        case TsubasaXConstants.groupDefault:
            nodes.isEmpty
                ? [TsubasaXConstants.outboundDirect]
                : [TsubasaXConstants.groupAuto, TsubasaXConstants.groupFallback] + nodes +
                [TsubasaXConstants.outboundDirect]
        case TsubasaXConstants.groupAI:
            [TsubasaXConstants.groupDefault] + nodes
        default:
            [TsubasaXConstants.outboundDirect, TsubasaXConstants.groupDefault]
        }
        return deduplicated(raw)
    }

    static func chain(_ selected: String, groups: [GroupSnapshotInfo]) -> String {
        let logicalSelected = OutboundDisplayName.logicalTag(for: selected)
        var current = selected
        var visited: Set<String> = [current]
        while let nested = groups.first(where: { $0.tag == current }),
              !nested.now.isEmpty,
              visited.insert(nested.now).inserted
        {
            current = nested.now
        }
        let logicalCurrent = OutboundDisplayName.logicalTag(for: current)
        guard logicalCurrent != logicalSelected else { return display(logicalSelected) }
        return "\(display(logicalSelected)) › \(display(logicalCurrent))"
    }

    @MainActor
    static func delay(for member: String, groupTag: String, appState: MacAppState) -> Int? {
        var current = member
        var visited: Set<String> = [current]
        while true {
            let logical = OutboundDisplayName.logicalTag(for: current)
            if let value = appState.nodeDelays[current].flatMap(\.self)
                ?? appState.nodeDelays[logical].flatMap(\.self)
            {
                return value
            }
            if let nested = appState.groups.first(where: { $0.tag == current }), !nested.now.isEmpty,
               visited.insert(nested.now).inserted
            {
                let nestedLogical = OutboundDisplayName.logicalTag(for: nested.now)
                if let nestedMS = nested.delays?[nested.now] ?? nested.delays?[nestedLogical] {
                    if let value = appState.nodeDelays[nested.now].flatMap(\.self)
                        ?? appState.nodeDelays[nestedLogical].flatMap(\.self)
                    {
                        return value
                    }
                    return Int(nestedMS)
                }
                current = nested.now
                continue
            }
            break
        }
        let logicalMember = OutboundDisplayName.logicalTag(for: member)
        if let group = appState.groups.first(where: { $0.tag == groupTag }),
           let ms = group.delays?[member] ?? group.delays?[logicalMember]
        {
            return Int(ms)
        }
        return nil
    }
}
