import AppKit
import Foundation
import Observation
import TsubasaXDesktopCore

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
    var connections: [DesktopActiveConnection] = []
    var downloadTotal: UInt64 = 0
    var uploadTotal: UInt64 = 0
    var filterScope: ConnectionsFilterScope = .all
    var searchText = ""
    var selectedConnectionID: DesktopActiveConnection.ID?
    var isInspectorPresented = true
    var sortOrder: [KeyPathComparator<DesktopActiveConnection>] = [
        KeyPathComparator(\.totalTraffic, order: .reverse),
    ]

    var filteredConnections: [DesktopActiveConnection] {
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
            return item.displayTarget.lowercased().contains(query)
                || item.displayProcess.lowercased().contains(query)
                || item.displayRule.lowercased().contains(query)
                || item.primaryOutbound.lowercased().contains(query)
        }
        return filtered.sorted(using: sortOrder)
    }

    var selectedConnection: DesktopActiveConnection? {
        guard let selectedConnectionID else { return nil }
        return connections.first(where: { $0.id == selectedConnectionID })
    }

    func apply(snapshot: DesktopConnectionsSnapshot) {
        downloadTotal = snapshot.downloadTotal
        uploadTotal = snapshot.uploadTotal
        connections = snapshot.connections
        if let selected = selectedConnectionID,
           !snapshot.connections.contains(where: { $0.id == selected })
        {
            selectedConnectionID = nil
        }
    }

    func clear() {
        connections = []
        downloadTotal = 0
        uploadTotal = 0
        selectedConnectionID = nil
    }
}
