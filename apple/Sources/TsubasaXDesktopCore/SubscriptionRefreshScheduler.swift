import Foundation
import TsubasaXShared

public enum SubscriptionRefreshScheduler {
    public static let defaultRetryBackoffSeconds: TimeInterval = 15 * 60

    public static func dueSubscriptionIDs(
        in subscriptions: [SubscriptionSource],
        now: Date = Date(),
        lastAttemptByID: [UUID: Date] = [:],
        retryBackoffSeconds: TimeInterval = defaultRetryBackoffSeconds
    ) -> [UUID] {
        subscriptions.compactMap { sub in
            guard let dueDate = nextDueDate(
                for: sub,
                now: now,
                lastAttempt: lastAttemptByID[sub.id],
                retryBackoffSeconds: retryBackoffSeconds
            ) else {
                return nil
            }
            return dueDate <= now ? sub.id : nil
        }
    }

    public static func nextDueDate(
        in subscriptions: [SubscriptionSource],
        now: Date = Date(),
        lastAttemptByID: [UUID: Date] = [:],
        retryBackoffSeconds: TimeInterval = defaultRetryBackoffSeconds
    ) -> Date? {
        var earliest: Date?
        for sub in subscriptions {
            guard let candidate = nextDueDate(
                for: sub,
                now: now,
                lastAttempt: lastAttemptByID[sub.id],
                retryBackoffSeconds: retryBackoffSeconds
            ) else {
                continue
            }
            if let current = earliest {
                earliest = min(current, candidate)
            } else {
                earliest = candidate
            }
        }
        return earliest
    }

    private static func nextDueDate(
        for sub: SubscriptionSource,
        now: Date,
        lastAttempt: Date?,
        retryBackoffSeconds: TimeInterval
    ) -> Date? {
        guard sub.enabled, let interval = sub.cadence.intervalSeconds else {
            return nil
        }
        let baseDue: Date = if let updatedAt = sub.lastUpdatedAt {
            updatedAt.addingTimeInterval(interval)
        } else {
            now
        }
        if let lastAttempt {
            let retryAfter = lastAttempt.addingTimeInterval(max(1, retryBackoffSeconds))
            return max(baseDue, retryAfter)
        }
        return baseDue
    }
}
