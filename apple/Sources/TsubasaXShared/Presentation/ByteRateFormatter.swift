import Foundation

public enum ByteRateFormatter {
    public static func formatRate(_ bytesPerSecond: Double) -> String {
        let clamped = max(0, bytesPerSecond)
        let units = ["B/s", "KiB/s", "MiB/s", "GiB/s"]
        var value = clamped
        var idx = 0
        while value >= 1024, idx < units.count - 1 {
            value /= 1024
            idx += 1
        }
        if idx == 0 {
            return "\(Int(value)) \(units[idx])"
        }
        return String(format: "%.1f %@", value, units[idx])
    }

    public static func formatBytes(_ bytes: UInt64) -> String {
        let units = ["B", "KiB", "MiB", "GiB", "TiB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1024, idx < units.count - 1 {
            value /= 1024
            idx += 1
        }
        if idx == 0 {
            return "\(bytes) B"
        }
        return String(format: "%.1f %@", value, units[idx])
    }

    public static func formatDecimalRate(_ bytesPerSecond: Double) -> String {
        let clamped = max(0, bytesPerSecond)
        let units = ["B/s", "KB/s", "MB/s", "GB/s"]
        var value = clamped
        var idx = 0
        while value >= 1000, idx < units.count - 1 {
            value /= 1000
            idx += 1
        }
        if idx == 0 {
            return "\(Int(value)) \(units[idx])"
        }
        return value >= 10 ? String(format: "%.0f %@", value, units[idx]) : String(format: "%.1f %@", value, units[idx])
    }

    public static func formatDecimalBytes(_ bytes: UInt64) -> String {
        let units = ["B", "KB", "MB", "GB", "TB"]
        var value = Double(bytes)
        var idx = 0
        while value >= 1000, idx < units.count - 1 {
            value /= 1000
            idx += 1
        }
        if idx == 0 {
            return "\(bytes) B"
        }
        return value >= 10 ? String(format: "%.0f %@", value, units[idx]) : String(format: "%.1f %@", value, units[idx])
    }
}
