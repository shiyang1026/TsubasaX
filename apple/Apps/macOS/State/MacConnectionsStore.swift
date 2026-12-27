import AppKit
import Foundation
import Observation
import TsubasaXDesktopCore
import TsubasaXShared

enum ConnectionsFilterScope: String, CaseIterable, Identifiable {
    case all
    case proxy
    case direct

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .all: return "全部"
        case .proxy: return "代理"
        case .direct: return "直连"
        }
    }
}

enum ConnectionsViewMode: String, CaseIterable, Identifiable {
    case detail
    case byApp

    var id: String {
        rawValue
    }

    func title(language: AppLanguage) -> String {
        switch self {
        case .detail: return AppStrings.text(.connectionsDetail, language: language)
        case .byApp: return AppStrings.text(.connectionsByApp, language: language)
        }
    }
}

@MainActor
final class ProcessIconCache {
    static let shared = ProcessIconCache()

    private let cache: NSCache<NSString, NSImage> = {
        let c = NSCache<NSString, NSImage>()
        c.countLimit = 128
        return c
    }()

    private init() {}

    func icon(forProcessPath path: String) -> NSImage {
        let trimmed = path.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            return NSWorkspace.shared.icon(for: .unixExecutable)
        }
        let lookupPath = resolveAppBundlePath(from: trimmed)
        let key = lookupPath as NSString
        if let hit = cache.object(forKey: key) {
            return hit
        }
        let image = NSWorkspace.shared.icon(forFile: lookupPath)
        image.size = NSSize(width: 18, height: 18)
        cache.setObject(image, forKey: key)
        return image
    }

    private func resolveAppBundlePath(from executablePath: String) -> String {
        if let range = executablePath.range(of: ".app/") {
            return String(executablePath[..<range.upperBound].dropLast())
        }
        return executablePath
    }
}

@Observable
@MainActor
final class MacConnectionsStore {
    var connections: [DesktopActiveConnection] = [] {
        didSet { rebuildDerivedCaches() }
    }

    var downloadTotal: UInt64 = 0
    var uploadTotal: UInt64 = 0
    var filterScope: ConnectionsFilterScope = .all {
        didSet {
            if oldValue != filterScope {
                rebuildDerivedCaches()
            }
        }
    }

    var viewMode: ConnectionsViewMode = .detail {
        didSet {
            if oldValue != viewMode, viewMode == .byApp {
                ensureGroupCachesCurrent()
            }
        }
    }

    var searchText = "" {
        didSet {
            if oldValue != searchText {
                rebuildDerivedCaches()
            }
        }
    }

    var selectedConnectionID: DesktopActiveConnection.ID?
    var isInspectorPresented = true
    var isHoverFrozen = false
    var expandedProcessIDs: Set<String> = []
    var sortOrder: [KeyPathComparator<DesktopActiveConnection>] = [
        KeyPathComparator(\.totalTraffic, order: .reverse),
    ] {
        didSet { rebuildDerivedCaches() }
    }

    @ObservationIgnored private var rateTracker = ConnectionRateTracker()
    @ObservationIgnored private var ratesByID: [String: ConnectionRateSample] = [:]
    @ObservationIgnored private var detailFreeze = ConnectionFreezeSnapshot<DesktopActiveConnection>()
    @ObservationIgnored private var groupFreeze = ConnectionFreezeSnapshot<ProcessConnectionGroup>()
    @ObservationIgnored private var cachedFiltered: [DesktopActiveConnection] = []
    @ObservationIgnored private var cachedGroups: [ProcessConnectionGroup] = []
    @ObservationIgnored private var cachedGroupChildren: [String: [DesktopActiveConnection]] = [:]
    @ObservationIgnored private var isGroupCacheDirty = true

    var filteredConnections: [DesktopActiveConnection] {
        cachedFiltered
    }

    var displayedConnections: [DesktopActiveConnection] {
        detailFreeze.resolve(liveItems: cachedFiltered)
    }

    var displayedProcessGroups: [ProcessConnectionGroup] {
        ensureGroupCachesCurrent()
        return groupFreeze.resolve(liveItems: cachedGroups)
    }

    var selectedConnection: DesktopActiveConnection? {
        guard let selectedConnectionID else { return nil }
        return connections.first(where: { $0.id == selectedConnectionID })
    }

    func setHoverFrozen(_ frozen: Bool) {
        guard isHoverFrozen != frozen else { return }
        isHoverFrozen = frozen
        detailFreeze.setFrozen(frozen, currentItems: cachedFiltered)
        if viewMode == .byApp {
            ensureGroupCachesCurrent()
            groupFreeze.setFrozen(frozen, currentItems: cachedGroups)
        } else if !frozen {
            groupFreeze.setFrozen(false, currentItems: [])
        }
    }

    func toggleGroupExpanded(_ groupID: String) {
        if expandedProcessIDs.contains(groupID) {
            expandedProcessIDs.remove(groupID)
        } else {
            expandedProcessIDs.insert(groupID)
        }
    }

    func connections(forGroup group: ProcessConnectionGroup) -> [DesktopActiveConnection] {
        ensureGroupCachesCurrent()
        return cachedGroupChildren[group.id] ?? []
    }

    func apply(snapshot: DesktopConnectionsSnapshot) {
        downloadTotal = snapshot.downloadTotal
        uploadTotal = snapshot.uploadTotal
        let samples = snapshot.connections.map {
            ConnectionTrafficCounter(id: $0.id, upload: $0.upload, download: $0.download)
        }
        ratesByID = rateTracker.update(samples: samples, at: Date().timeIntervalSinceReferenceDate)
        connections = snapshot.connections
        if let selected = selectedConnectionID,
           !snapshot.connections.contains(where: { $0.id == selected })
        {
            selectedConnectionID = nil
        }
    }

    func clear() {
        ratesByID = [:]
        rateTracker.reset()
        detailFreeze.reset()
        groupFreeze.reset()
        isHoverFrozen = false
        downloadTotal = 0
        uploadTotal = 0
        selectedConnectionID = nil
        connections = []
    }

    private func rebuildDerivedCaches() {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let filtered = connections.filter { item in
            switch filterScope {
            case .all:
                break
            case .proxy:
                if item.isDirect { return false }
            case .direct:
                if !item.isDirect { return false }
            }
            guard !query.isEmpty else { return true }
            return item.displayTarget.localizedCaseInsensitiveContains(query)
                || item.displayProcess.localizedCaseInsensitiveContains(query)
                || item.displayRule.localizedCaseInsensitiveContains(query)
                || item.primaryOutbound.localizedCaseInsensitiveContains(query)
        }
        cachedFiltered = filtered.sorted(using: sortOrder)
        isGroupCacheDirty = true
        if viewMode == .byApp {
            ensureGroupCachesCurrent()
        }
    }

    private func ensureGroupCachesCurrent() {
        guard isGroupCacheDirty else { return }
        isGroupCacheDirty = false
        var records: [ConnectionGroupRecord] = []
        records.reserveCapacity(cachedFiltered.count)
        var childrenByGroup: [String: [DesktopActiveConnection]] = [:]

        for conn in cachedFiltered {
            let rate = ratesByID[conn.id] ?? ConnectionRateSample()
            let normalizedName = ConnectionGrouping.normalizeProcessName(
                conn.displayProcess,
                processPath: conn.metadata.sanitizedProcessPath
            )
            let groupKey = normalizedName.lowercased()
            childrenByGroup[groupKey, default: []].append(conn)
            records.append(
                ConnectionGroupRecord(
                    id: conn.id,
                    processName: normalizedName,
                    processPath: conn.metadata.sanitizedProcessPath,
                    target: conn.displayTarget,
                    outbound: ConnectionChainText.label(for: conn),
                    rule: conn.displayRule,
                    network: conn.metadata.network,
                    upload: conn.upload,
                    download: conn.download,
                    uploadRate: rate.uploadRate,
                    downloadRate: rate.downloadRate,
                    isDirect: conn.isDirect
                )
            )
        }
        cachedGroups = ConnectionGrouping.aggregate(records: records, sortBy: .totalTraffic, ascending: false)
        cachedGroupChildren = childrenByGroup
    }
}
