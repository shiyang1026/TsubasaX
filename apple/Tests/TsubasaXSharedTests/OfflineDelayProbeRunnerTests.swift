import Foundation
import Testing
@testable import TsubasaXCoreBridge
@testable import TsubasaXShared

struct OfflineDelayProbeRunnerTests {
    private let samplePSK = String(repeating: "ab", count: 32)

    @Test func resolvesNestedCustomGroupsAndSkipsBuiltinsAndCycles() {
        var config = AppConfig()
        config.nodes = [
            TsubasaNode(name: "JP-1", server: "198.51.100.1:443", derivedPSK: samplePSK),
            TsubasaNode(name: "SG-1", server: "198.51.100.2:443", derivedPSK: samplePSK),
            TsubasaNode(name: "Disabled", server: "198.51.100.3:443", derivedPSK: samplePSK, enabled: false),
        ]
        config.customGroups = [
            CustomGroupConfig(tag: "Asia", groupType: .selector, outbounds: ["JP-1", "Cycle", "direct", "Disabled"]),
            CustomGroupConfig(tag: "Cycle", groupType: .fallback, outbounds: ["Asia", "SG-1"]),
        ]

        #expect(OfflineDelayProbeRunner.resolveTargetNodeTags(groupTag: "Asia", config: config) == ["JP-1", "SG-1"])
        #expect(
            OfflineDelayProbeRunner.resolveTargetNodeTags(groupTag: TsubasaXConstants.groupDefault, config: config)
                == ["JP-1", "SG-1"]
        )
        #expect(OfflineDelayProbeRunner.resolveTargetNodeTags(groupTag: "JP-1", config: config) == ["JP-1"])
        #expect(OfflineDelayProbeRunner.resolveTargetNodeTags(groupTag: "Disabled", config: config).isEmpty)
    }

    @Test func batchesTargetsClosesEachServiceAndFreesOSMemory() async throws {
        var config = AppConfig()
        config.nodes = [
            TsubasaNode(name: "N1", server: "198.51.100.1:443", derivedPSK: samplePSK),
            TsubasaNode(name: "N2", server: "198.51.100.2:443", derivedPSK: samplePSK),
            TsubasaNode(name: "N3", server: "198.51.100.3:443", derivedPSK: samplePSK),
        ]
        let runtime = FakeProbeRuntime(
            singleDelay: 48,
            groupDelays: ["N1": 35]
        )
        let prepareCalls = LockedCounter()
        let runner = OfflineDelayProbeRunner(
            runtime: runtime,
            batchSize: 2,
            timeoutMS: 3000,
            prepareRuntime: { prepareCalls.increment() }
        )
        let collector = BatchCollector()

        try await runner.probe(
            config: config,
            nodeSecrets: [:],
            targetTags: ["N1", "N2", "N1", "N3", "Missing"]
        ) { batch in
            await collector.append(batch)
        }

        let batches = await collector.snapshot()
        #expect(batches.count == 2)
        // First batch has 2 nodes: N1 returns 35, missing N2 defaults to timeout 0.
        #expect(batches[0] == ["N1": 35, "N2": 0])
        // Second batch has 1 node: uses single urlTestOutbound path.
        #expect(batches[1] == ["N3": 48])
        #expect(prepareCalls.value == 1)
        #expect(runtime.createdServiceCount == 2)
        #expect(runtime.closedServiceCount == 2)
        #expect(runtime.freeMemoryCalls == 2)
        #expect(runtime.capturedTargetBatches == [["N1", "N2"], ["N3"]])
    }

    @Test func singleProbeErrorMapsToZeroTimeoutAndStillReclaims() async throws {
        var config = AppConfig()
        config.nodes = [TsubasaNode(name: "N1", server: "198.51.100.1:443", derivedPSK: samplePSK)]
        let runtime = FakeProbeRuntime(singleError: CoreBridgeError.coreFailure("timeout"))
        let runner = OfflineDelayProbeRunner(runtime: runtime, batchSize: 4)
        let collector = BatchCollector()

        try await runner.probe(config: config, nodeSecrets: [:], targetTags: ["N1"]) { batch in
            await collector.append(batch)
        }

        let batches = await collector.snapshot()
        #expect(batches == [["N1": 0]])
        #expect(runtime.closedServiceCount == 1)
        #expect(runtime.freeMemoryCalls == 1)
    }

    @Test func concurrentProbesNeverOverlapTwoServices() async throws {
        var config = AppConfig()
        config.nodes = [
            TsubasaNode(name: "N1", server: "198.51.100.1:443", derivedPSK: samplePSK),
            TsubasaNode(name: "N2", server: "198.51.100.2:443", derivedPSK: samplePSK),
        ]
        let frozenConfig = config
        let runtime = FakeProbeRuntime(singleDelay: 15, probeSleepMillis: 40)
        let runner = OfflineDelayProbeRunner(runtime: runtime, batchSize: 1)

        try await withThrowingTaskGroup(of: Void.self) { group in
            group.addTask {
                try await runner.probe(config: frozenConfig, nodeSecrets: [:], targetTags: ["N1"]) { _ in }
            }
            group.addTask {
                try await runner.probe(config: frozenConfig, nodeSecrets: [:], targetTags: ["N2"]) { _ in }
            }
            try await group.waitForAll()
        }

        #expect(runtime.maxConcurrentServices == 1)
        #expect(runtime.createdServiceCount == 2)
        #expect(runtime.closedServiceCount == 2)
    }
}

private actor BatchCollector {
    private var batches: [[String: Int]] = []

    func append(_ batch: [String: Int]) {
        batches.append(batch)
    }

    func snapshot() -> [[String: Int]] {
        batches
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

private final class FakeProbeRuntime: CoreRuntimeProvider, @unchecked Sendable {
    private let lock = NSLock()
    private let singleDelay: Int32
    private let singleError: (any Error)?
    private let groupDelays: [String: UInt16]
    private let probeSleepMillis: UInt32
    private var created = 0
    private var closed = 0
    private var activeServices = 0
    private var peakActiveServices = 0
    private var freed = 0
    private var batches: [[String]] = []

    init(
        singleDelay: Int32 = 25,
        singleError: (any Error)? = nil,
        groupDelays: [String: UInt16] = [:],
        probeSleepMillis: UInt32 = 0
    ) {
        self.singleDelay = singleDelay
        self.singleError = singleError
        self.groupDelays = groupDelays
        self.probeSleepMillis = probeSleepMillis
    }

    var createdServiceCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return created
    }

    var closedServiceCount: Int {
        lock.lock()
        defer { lock.unlock() }
        return closed
    }

    var maxConcurrentServices: Int {
        lock.lock()
        defer { lock.unlock() }
        return peakActiveServices
    }

    var freeMemoryCalls: Int {
        lock.lock()
        defer { lock.unlock() }
        return freed
    }

    var capturedTargetBatches: [[String]] {
        lock.lock()
        defer { lock.unlock() }
        return batches
    }

    func version() -> String { "fake" }
    func coreVersion() -> String { "fake" }
    func singBoxVersion() -> String { "fake" }
    func deriveTsubasaPSK(password _: String) throws -> String { "" }
    func validateSRS(data _: Data) throws {}
    func ensureBaselineRulesets(directory _: String) throws -> String { "" }
    func checkConfig(_: String) throws {}
    func readMemoryStats() -> MemoryStatsSnapshot { MemoryStatsSnapshot() }

    func freeOSMemory() {
        lock.lock()
        freed += 1
        lock.unlock()
    }

    func buildDelayProbeProfileJSON(_ requestJSON: String) throws -> String {
        let req = try JSONDecoder().decode(CoreSSOTDelayProbeRequest.self, from: Data(requestJSON.utf8))
        lock.lock()
        batches.append(req.targetNodes ?? [])
        lock.unlock()
        return "{\"config_json\":\"{}\",\"server_hosts\":[]}"
    }

    func makeDetachedService(configJSON _: String) throws -> any CoreServiceHandle {
        lock.lock()
        created += 1
        activeServices += 1
        peakActiveServices = max(peakActiveServices, activeServices)
        lock.unlock()
        return FakeProbeServiceHandle(
            singleDelay: singleDelay,
            singleError: singleError,
            groupDelays: groupDelays,
            probeSleepMillis: probeSleepMillis
        ) { [weak self] in
            guard let self else { return }
            lock.lock()
            closed += 1
            activeServices = max(0, activeServices - 1)
            lock.unlock()
        }
    }
}

private final class FakeProbeServiceHandle: CoreServiceHandle, @unchecked Sendable {
    private let singleDelay: Int32
    private let singleError: (any Error)?
    private let groupDelays: [String: UInt16]
    private let probeSleepMillis: UInt32
    private let onClose: @Sendable () -> Void

    init(
        singleDelay: Int32,
        singleError: (any Error)?,
        groupDelays: [String: UInt16],
        probeSleepMillis: UInt32,
        onClose: @escaping @Sendable () -> Void
    ) {
        self.singleDelay = singleDelay
        self.singleError = singleError
        self.groupDelays = groupDelays
        self.probeSleepMillis = probeSleepMillis
        self.onClose = onClose
    }

    func start() throws {}
    func close() throws { onClose() }
    func closeIdleConnections() {}
    func handleMemoryPressure(_: CoreMemoryPressureLevel) {}
    func resetNetwork() throws {}
    func statusSnapshotJSON() throws -> Data { Data() }
    func groupsSnapshotJSON() throws -> Data { Data() }
    func connectionsSnapshotJSON(limit _: Int32) throws -> Data { Data() }
    func queryControlRoute(path _: String) throws -> Data { Data() }
    func setOutboundMode(_: String) throws {}
    func selectOutbound(group _: String, outbound _: String) throws {}
    func closeConnection(id _: String) throws {}
    func closeAllConnections() throws {}

    func urlTestOutbound(tag _: String, url _: String, timeoutMS _: Int32) throws -> Int32 {
        if probeSleepMillis > 0 {
            Thread.sleep(forTimeInterval: Double(probeSleepMillis) / 1000.0)
        }
        if let singleError {
            throw singleError
        }
        return singleDelay
    }

    func urlTestGroupJSON(group _: String, url _: String, timeoutMS _: Int32) throws -> Data {
        try JSONEncoder().encode(groupDelays)
    }
}
