import SwiftUI
import TsubasaXDesignSystem
import TsubasaXDesktopCore
import TsubasaXShared

struct OverviewQuickOutboundCard: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState

    var body: some View {
        MacCard(padding: 15) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("快捷出口")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                    Spacer()
                    Button {
                        appState.activeTab = .policies
                    } label: {
                        Text("全部策略 ›")
                            .font(.system(size: 11.5))
                            .foregroundStyle(MacPalette.brand(scheme))
                    }
                    .buttonStyle(.plain)
                }
                groupRow(tag: TsubasaXConstants.groupDefault)
                groupRow(tag: TsubasaXConstants.groupAI)
                groupRow(tag: TsubasaXConstants.groupDirectCN)
            }
        }
    }

    private func groupRow(tag: String) -> some View {
        let group = appState.groups.first(where: { $0.tag == tag })
        let members = group?.all ?? MacOutboundNaming.defaultMembers(
            for: tag,
            activeNodes: appState.config.activeNodes
        )
        let selected = group?.now
            ?? appState.config.selectedMembers[tag]
            ?? members.first
            ?? TsubasaXConstants.outboundDirect

        return HStack(spacing: 8) {
            Text(tag)
                .font(.system(size: 12.5, weight: .medium))
                .foregroundStyle(MacPalette.primaryText(scheme))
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

            delayLabel(selected: selected, delayMS: MacOutboundNaming.delay(
                for: selected,
                groupTag: tag,
                appState: appState
            ))
            .frame(width: 48, alignment: .trailing)
        }
    }

    @ViewBuilder
    private func delayLabel(selected: String, delayMS: Int?) -> some View {
        let font = Font.system(size: 11.5, weight: .semibold).monospacedDigit()
        if MacOutboundNaming.isDirect(selected) {
            Text("直连").font(font).foregroundStyle(MacPalette.secondaryText(scheme))
        } else if let delayMS {
            Text(delayMS > 0 ? "\(delayMS) ms" : "超时").font(font).foregroundStyle(MacPalette.latency(delayMS, scheme))
        } else {
            Text("—").font(font).foregroundStyle(MacPalette.tertiaryText(scheme))
        }
    }
}

struct OverviewLocalAccessCard: View {
    @Environment(\.colorScheme) private var scheme
    let appState: MacAppState

    var body: some View {
        let shellTag = appState.config.settings.desktopPreferences.shellExportFormat == .fish ? "fish" : "zsh"
        let modeTitle = appState.helperMode == .privilegedDaemon ? "系统特权服务" : "用户态零提权"
        MacCard(padding: 15) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("本地接入")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                    Spacer()
                    Text(appState.config.settings.desktopNetwork.allowLAN ? "允许局域网" : "仅本机")
                        .font(.system(size: 11))
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }

                row("混合端口（HTTP / SOCKS5）") {
                    Button {
                        appState.copyText(appState.resolvedMixedAddr, toastMessage: "已复制本地监听地址")
                    } label: {
                        HStack(spacing: 6) {
                            Text(appState.resolvedMixedAddr)
                                .font(.system(size: 12.5, weight: .semibold, design: .monospaced))
                                .foregroundStyle(MacPalette.primaryText(scheme))
                            Image(systemName: "doc.on.doc")
                                .font(.system(size: 11))
                                .foregroundStyle(MacPalette.tertiaryText(scheme))
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .help("复制本地监听地址")
                }

                row("终端代理命令") {
                    Button {
                        appState.copyShellExportCommand()
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: "terminal")
                                .font(.system(size: 10.5))
                            Text("复制 export（\(shellTag)）")
                                .font(.system(size: 11.5, weight: .medium))
                        }
                        .foregroundStyle(MacPalette.primaryText(scheme))
                        .padding(.horizontal, 9)
                        .frame(height: 24)
                        .background(
                            MacPalette.subtleFill(scheme),
                            in: RoundedRectangle(cornerRadius: 6, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .help("复制代理环境变量 (⌘⇧C)")
                }

                row("后台模式") {
                    Text(modeTitle)
                        .font(.system(size: 12))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                }
            }
        }
    }

    private func row(_ title: String, @ViewBuilder trailing: () -> some View) -> some View {
        HStack {
            Text(title)
                .font(.system(size: 12.5))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            Spacer()
            trailing()
        }
        .frame(height: 22)
    }
}

struct MacLastSessionCard: View {
    @Environment(\.colorScheme) private var scheme
    let summary: LastSessionSummary

    var body: some View {
        MacCard(padding: 16) {
            VStack(alignment: .leading, spacing: 12) {
                HStack(alignment: .firstTextBaseline) {
                    Text("上次会话")
                        .font(.system(size: 12.5, weight: .medium))
                        .foregroundStyle(MacPalette.secondaryText(scheme))
                    Spacer()
                    Text(summary.endedAt, format: .dateTime.month().day().hour().minute())
                        .font(.system(size: 11).monospacedDigit())
                        .foregroundStyle(MacPalette.tertiaryText(scheme))
                }
                HStack(spacing: 28) {
                    metric("会话时长", durationText)
                    metric("总下载", DesktopByteFormat.bytes(summary.downloadBytes))
                    metric("总上传", DesktopByteFormat.bytes(summary.uploadBytes))
                    metric("峰值连接", "\(summary.peakConnections)")
                    Spacer()
                }
            }
        }
    }

    private var durationText: String {
        DesktopElapsedFormat.clock(seconds: Int(summary.endedAt.timeIntervalSince(summary.startedAt)))
    }

    private func metric(_ title: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
                .font(.system(size: 11))
                .foregroundStyle(MacPalette.secondaryText(scheme))
            Text(value)
                .font(.system(size: 14, weight: .semibold).monospacedDigit())
                .foregroundStyle(MacPalette.primaryText(scheme))
        }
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
            if let direct = appState.nodeDelays[current] ?? appState.nodeDelays[logical], let value = direct {
                return value
            }
            if let nested = appState.groups.first(where: { $0.tag == current }), !nested.now.isEmpty,
               visited.insert(nested.now).inserted
            {
                let nestedLogical = OutboundDisplayName.logicalTag(for: nested.now)
                if let nestedMS = nested.delays?[nested.now] ?? nested.delays?[nestedLogical] {
                    if let cached = appState.nodeDelays[nested.now] ?? appState.nodeDelays[nestedLogical],
                       let value = cached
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
