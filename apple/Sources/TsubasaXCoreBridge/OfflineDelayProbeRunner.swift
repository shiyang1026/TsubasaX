import Foundation
import TsubasaXShared

// Runs offline node delay probes in small sequential batches using short-lived inbound-free core instances
// so host-app memory peaks stay bounded even for large subscriptions.
public actor OfflineDelayProbeRunner {
    public static let defaultIOSBatchSize = 8
    public static let defaultTimeoutMS: Int32 = 5000

    private let runtime: any CoreRuntimeProvider
    private let batchSize: Int
    private let timeoutMS: Int32
    private let platform: String
    private let prepareRuntime: (@Sendable () throws -> Void)?
    private var didPrepareRuntime = false
    private var isRunningProbe = false
    private var waiters: [ProbeWaiter] = []

    private struct ProbeWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    public init(
        runtime: any CoreRuntimeProvider,
        batchSize: Int = OfflineDelayProbeRunner.defaultIOSBatchSize,
        timeoutMS: Int32 = OfflineDelayProbeRunner.defaultTimeoutMS,
        platform: String = "ios",
        prepareRuntime: (@Sendable () throws -> Void)? = nil
    ) {
        self.runtime = runtime
        self.batchSize = max(1, batchSize)
        self.timeoutMS = max(500, timeoutMS)
        self.platform = platform
        self.prepareRuntime = prepareRuntime
    }

    public func probe(
        config: AppConfig,
        nodeSecrets: [UUID: NodeSecretCredentials],
        targetTags: [String],
        onBatch: @escaping @Sendable ([String: Int]) async -> Void
    ) async throws {
        let activeTagSet = Set(config.activeNodes.map(\.name))
        var seen = Set<String>()
        let orderedTargets = targetTags.filter { activeTagSet.contains($0) && seen.insert($0).inserted }
        guard !orderedTargets.isEmpty else { return }

        // Swift actors are reentrant across suspension points; gate probes explicitly so at most one BoxService runs.
        try await acquireSlot()
        defer { releaseSlot() }
        try Task.checkCancellation()

        if !didPrepareRuntime {
            try prepareRuntime?()
            didPrepareRuntime = true
        }

        let trimmedURL = config.settings.urlTestURL.trimmingCharacters(in: .whitespacesAndNewlines)
        let testURL = trimmedURL.isEmpty ? TsubasaXConstants.defaultURLTest : trimmedURL

        var offset = 0
        while offset < orderedTargets.count {
            try Task.checkCancellation()
            let end = min(offset + batchSize, orderedTargets.count)
            let batch = Array(orderedTargets[offset..<end])
            offset = end

            let request = CoreSSOTDelayProbeRequest.from(
                config: config,
                nodeSecrets: nodeSecrets,
                options: CoreSSOTDelayProbeOptions(
                    targetNodes: batch,
                    controlAddr: "",
                    bearerToken: nil,
                    platform: platform
                )
            )
            let profile = try CoreSSOTBridge.buildDelayProbeProfile(request: request, runtime: runtime)
            let batchDelays = try await runBatch(
                configJSON: profile.configJSON,
                tags: batch,
                testURL: testURL
            )
            try Task.checkCancellation()
            await onBatch(batchDelays)
        }
    }

    public static func resolveTargetNodeTags(groupTag: String, config: AppConfig) -> [String] {
        let activeNames = config.activeNodes.map(\.name)
        let activeSet = Set(activeNames)
        guard !activeSet.isEmpty else { return [] }

        if activeSet.contains(groupTag) {
            return [groupTag]
        }

        var visitedGroups = Set<String>()
        return collectNodeTags(
            forGroup: groupTag,
            config: config,
            activeNames: activeNames,
            activeSet: activeSet,
            visitedGroups: &visitedGroups
        )
    }

    private static func collectNodeTags(
        forGroup groupTag: String,
        config: AppConfig,
        activeNames: [String],
        activeSet: Set<String>,
        visitedGroups: inout Set<String>
    ) -> [String] {
        guard visitedGroups.insert(groupTag).inserted else { return [] }
        switch groupTag {
        case TsubasaXConstants.groupDefault,
             TsubasaXConstants.groupAI,
             TsubasaXConstants.groupAuto,
             TsubasaXConstants.groupFallback:
            return activeNames
        case TsubasaXConstants.groupDirectCN:
            return activeNames
        default:
            break
        }
        guard let custom = config.customGroups.first(where: { $0.tag == groupTag }) else {
            return []
        }
        var seen = Set<String>()
        var resolved: [String] = []
        for member in custom.outbounds {
            if activeSet.contains(member) {
                if seen.insert(member).inserted {
                    resolved.append(member)
                }
            } else if member != TsubasaXConstants.outboundDirect, member != TsubasaXConstants.outboundBlock {
                let nested = collectNodeTags(
                    forGroup: member,
                    config: config,
                    activeNames: activeNames,
                    activeSet: activeSet,
                    visitedGroups: &visitedGroups
                )
                for tag in nested where seen.insert(tag).inserted {
                    resolved.append(tag)
                }
            }
        }
        return resolved
    }

    private func acquireSlot() async throws {
        if !isRunningProbe {
            isRunningProbe = true
            return
        }
        let waiterID = UUID()
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                enqueueWaiter(id: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func enqueueWaiter(id: UUID, continuation: CheckedContinuation<Void, any Error>) {
        if Task.isCancelled {
            continuation.resume(throwing: CancellationError())
            return
        }
        if !isRunningProbe {
            isRunningProbe = true
            continuation.resume()
            return
        }
        waiters.append(ProbeWaiter(id: id, continuation: continuation))
    }

    private func cancelWaiter(id: UUID) {
        guard let idx = waiters.firstIndex(where: { $0.id == id }) else { return }
        let waiter = waiters.remove(at: idx)
        waiter.continuation.resume(throwing: CancellationError())
    }

    private func releaseSlot() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
        } else {
            isRunningProbe = false
        }
    }

    private func runBatch(
        configJSON: String,
        tags: [String],
        testURL: String
    ) async throws -> [String: Int] {
        let runtime = runtime
        let timeoutMS = timeoutMS
        let handleBox = ActiveServiceBox()

        return try await withTaskCancellationHandler {
            try await Task.detached(priority: .utility) {
                let service = try runtime.makeDetachedService(configJSON: configJSON)
                guard handleBox.install(service) else {
                    try? service.close()
                    throw CancellationError()
                }
                defer {
                    handleBox.clear()
                    try? service.close()
                    runtime.freeOSMemory()
                }

                try service.start()
                if handleBox.isCancelled {
                    throw CancellationError()
                }

                var result: [String: Int] = [:]
                result.reserveCapacity(tags.count)
                if tags.count == 1, let single = tags.first {
                    do {
                        let delay = try service.urlTestOutbound(tag: single, url: testURL, timeoutMS: timeoutMS)
                        result[single] = max(0, Int(delay))
                    } catch {
                        result[single] = 0
                    }
                    return result
                }

                let raw = try service.urlTestGroupJSON(
                    group: TsubasaXConstants.groupDefault,
                    url: testURL,
                    timeoutMS: timeoutMS
                )
                let parsed = (try? JSONDecoder().decode([String: UInt16].self, from: raw)) ?? [:]
                for tag in tags {
                    result[tag] = Int(parsed[tag] ?? 0)
                }
                return result
            }.value
        } onCancel: {
            handleBox.cancelAndClose()
        }
    }
}

private final class ActiveServiceBox: @unchecked Sendable {
    private let lock = NSLock()
    private var service: (any CoreServiceHandle)?
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func install(_ handle: any CoreServiceHandle) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if cancelled {
            return false
        }
        service = handle
        return true
    }

    func clear() {
        lock.lock()
        service = nil
        lock.unlock()
    }

    func cancelAndClose() {
        lock.lock()
        cancelled = true
        let current = service
        service = nil
        lock.unlock()
        try? current?.close()
    }
}
