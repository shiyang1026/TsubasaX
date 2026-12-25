import Foundation
import Observation
import TsubasaXDesktopCore
import TsubasaXShared

enum LogFilterLevel: String, CaseIterable, Identifiable {
    case all
    case info
    case warning
    case error

    var id: String {
        rawValue
    }

    var title: String {
        switch self {
        case .all: return "全部"
        case .info: return "信息"
        case .warning: return "警告"
        case .error: return "错误"
        }
    }
}

struct MacLogLineItem: Identifiable, Equatable {
    let id: UInt64
    let timestamp: Date
    let level: String
    let message: String

    var normalizedLevel: LogFilterLevel {
        switch level.lowercased() {
        case "error", "fatal", "panic":
            return .error
        case "warn", "warning":
            return .warning
        default:
            return .info
        }
    }

    var badgeText: String {
        switch normalizedLevel {
        case .error: return "ERROR"
        case .warning: return "WARN"
        case .info, .all: return "INFO"
        }
    }
}

@Observable
@MainActor
final class MacLogStore {
    private static let maxMemoryEntries = 1000
    private static let timeFormatter: DateFormatter = {
        let df = DateFormatter()
        df.dateFormat = "HH:mm:ss"
        return df
    }()

    var entries: [MacLogLineItem] = []
    var filterLevel: LogFilterLevel = .all
    var searchText = ""
    var isPaused = false
    var diskUsageBytes: UInt64 = 0

    private var nextID: UInt64 = 1

    var filteredEntries: [MacLogLineItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return entries.filter { item in
            if filterLevel != .all, item.normalizedLevel != filterLevel {
                return false
            }
            guard !query.isEmpty else { return true }
            return item.message.lowercased().contains(query)
                || item.badgeText.lowercased().contains(query)
        }
    }

    func append(event: StreamLogEvent, now: Date = Date()) {
        guard !isPaused else { return }
        let scrubbed = TsubasaXLogging.redactText(event.payload)
        appendRaw(level: event.level, message: scrubbed, now: now)
    }

    func appendAppEvent(level: String, message: String, now: Date = Date()) {
        let scrubbed = TsubasaXLogging.redactText(message)
        appendRaw(level: level, message: scrubbed, now: now)
    }

    func clear() {
        entries.removeAll(keepingCapacity: true)
    }

    func formatTimestamp(_ date: Date) -> String {
        Self.timeFormatter.string(from: date)
    }

    private func appendRaw(level: String, message: String, now: Date) {
        let item = MacLogLineItem(id: nextID, timestamp: now, level: level, message: message)
        nextID &+= 1
        entries.append(item)
        if entries.count > Self.maxMemoryEntries {
            entries.removeFirst(entries.count - Self.maxMemoryEntries)
        }
    }
}
