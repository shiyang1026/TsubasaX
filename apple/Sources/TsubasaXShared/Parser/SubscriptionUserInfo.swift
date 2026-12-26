import Foundation

// Parses the de facto `Subscription-Userinfo` response header
// (`upload=...; download=...; total=...; expire=...`) shared by Clash-family subscription panels.
public struct SubscriptionUserInfo: Codable, Sendable, Equatable {
    public static let headerName = "Subscription-Userinfo"

    public let upload: UInt64
    public let download: UInt64
    public let total: UInt64
    public let expire: Date?

    public init(upload: UInt64 = 0, download: UInt64 = 0, total: UInt64 = 0, expire: Date? = nil) {
        self.upload = upload
        self.download = download
        self.total = total
        self.expire = expire
    }

    public static func parse(_ header: String) -> SubscriptionUserInfo? {
        var values: [String: UInt64] = [:]
        for segment in header.split(separator: ";") {
            let pair = segment.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard pair.count == 2 else { continue }
            let key = pair[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard knownKeys.contains(key), let number = parseNumber(pair[1]) else { continue }
            values[key] = number
        }
        guard !values.isEmpty else { return nil }
        let expireSeconds = values["expire"] ?? 0
        return SubscriptionUserInfo(
            upload: values["upload"] ?? 0,
            download: values["download"] ?? 0,
            total: values["total"] ?? 0,
            expire: expireSeconds > 0 ? Date(timeIntervalSince1970: TimeInterval(expireSeconds)) : nil
        )
    }

    public var usedBytes: UInt64 {
        let (sum, overflow) = upload.addingReportingOverflow(download)
        return overflow ? UInt64.max : sum
    }

    public var hasQuota: Bool {
        total > 0
    }

    public var remainingBytes: UInt64? {
        guard hasQuota else { return nil }
        return total > usedBytes ? total - usedBytes : 0
    }

    public var usageFraction: Double? {
        guard hasQuota else { return nil }
        return min(1, Double(usedBytes) / Double(total))
    }

    public func isExpired(at now: Date = Date()) -> Bool {
        guard let expire else { return false }
        return expire <= now
    }

    public func daysUntilExpiry(from now: Date = Date(), calendar: Calendar = .current) -> Int? {
        guard let expire else { return nil }
        let start = calendar.startOfDay(for: now)
        let end = calendar.startOfDay(for: expire)
        return calendar.dateComponents([.day], from: start, to: end).day
    }

    private static let knownKeys: Set<String> = ["upload", "download", "total", "expire"]

    // Panels emit integers, floats, or scientific notation; negative or non-finite values are discarded.
    private static func parseNumber(_ raw: Substring) -> UInt64? {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        if let integer = UInt64(trimmed) {
            return integer
        }
        guard let value = Double(trimmed), value.isFinite, value >= 0 else { return nil }
        if value >= Double(UInt64.max) {
            return UInt64.max
        }
        return UInt64(value.rounded(.down))
    }
}
