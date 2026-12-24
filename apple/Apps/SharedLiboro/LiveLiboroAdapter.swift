import Foundation
import OroCoreBridge
import OroShared

#if canImport(Liboro)
import Liboro

public final class LiveLiboroRuntime: CoreRuntimeProvider, @unchecked Sendable {
    public init() {}

    public func configure(paths: OroContainerPaths, memoryLimitBytes: Int64? = nil) throws {
        let options = LiboroSetupOptions()
        options.basePath = paths.privateRoot.path
        options.workingPath = paths.extensionWorkingDirectory.path
        options.tempPath = paths.extensionTempDirectory.path
        if let memoryLimitBytes {
            options.memoryLimitBytes = memoryLimitBytes
        }
        var err: NSError?
        guard LiboroSetup(options, &err) else {
            throw err ?? CoreBridgeError.coreFailure("LiboroSetup 失败")
        }
    }

    public func version() -> String {
        LiboroVersion()
    }

    public func coreVersion() -> String {
        LiboroCoreVersion()
    }

    public func singBoxVersion() -> String {
        LiboroSingBoxVersion()
    }

    public func deriveTsubasaPSK(password: String) throws -> String {
        var err: NSError?
        let result = LiboroDeriveTsubasaPSK(password, &err)
        if let err {
            throw err
        }
        return result
    }

    public func validateSRS(data: Data) throws {
        var err: NSError?
        guard LiboroValidateSRS(data, &err) else {
            throw err ?? CoreBridgeError.coreFailure("SRS 规则集校验失败")
        }
    }

    public func ensureBaselineRulesets(directory: String) throws -> String {
        var err: NSError?
        let manifest = LiboroEnsureBaselineRulesets(directory, &err)
        if let err {
            throw err
        }
        return manifest
    }

    public func checkConfig(_ json: String) throws {
        var err: NSError?
        guard LiboroCheckConfig(json, &err) else {
            throw err ?? CoreBridgeError.coreFailure("核心配置校验失败")
        }
    }

    public func readProcessFootprint() -> UInt64 {
        UInt64(max(0, LiboroReadProcessFootprint()))
    }

    public func readMemoryStats() -> MemoryStatsSnapshot {
        guard let raw = LiboroReadMemoryStats() else {
            return MemoryStatsSnapshot()
        }
        return MemoryStatsSnapshot(
            processFootprint: UInt64(max(0, raw.processFootprint)),
            availableMemory: UInt64(max(0, raw.availableMemory)),
            heapAlloc: UInt64(max(0, raw.heapAlloc)),
            heapInuse: UInt64(max(0, raw.heapInuse)),
            heapIdle: UInt64(max(0, raw.heapIdle)),
            heapReleased: UInt64(max(0, raw.heapReleased)),
            numGoroutine: Int(raw.numGoroutine)
        )
    }

    public func freeOSMemory() {
        LiboroFreeOSMemory()
    }
}

public final class LiveLiboroServiceHandle: CoreServiceHandle, @unchecked Sendable {
    private let service: LiboroBoxService

    public init(service: LiboroBoxService) {
        self.service = service
    }

    public func start() throws {
        try service.start()
    }

    public func close() throws {
        try service.close()
    }

    public func closeIdleConnections() {
        service.closeIdleConnections()
    }

    public func handleMemoryPressure(_ level: CoreMemoryPressureLevel) {
        service.handleMemoryPressure(level.rawValue)
    }

    public func resetNetwork() throws {
        try service.resetNetwork()
    }

    public func statusSnapshotJSON() throws -> Data {
        try service.statusSnapshotJSON()
    }

    public func groupsSnapshotJSON() throws -> Data {
        try service.groupsSnapshotJSON()
    }

    public func connectionsSnapshotJSON(limit: Int32) throws -> Data {
        try service.connectionsSnapshotJSON(limit)
    }

    public func queryControlRoute(path: String) throws -> Data {
        try service.queryControlRoute(path)
    }

    public func setOutboundMode(_ mode: String) throws {
        try service.setOutboundMode(mode)
    }

    public func selectOutbound(group: String, outbound: String) throws {
        try service.selectOutbound(group, outboundTag: outbound)
    }

    public func closeConnection(id: String) throws {
        try service.closeConnection(id)
    }

    public func closeAllConnections() throws {
        try service.closeAllConnections()
    }

    public func urlTestOutbound(tag: String, url: String, timeoutMS: Int32) throws -> Int32 {
        var delay: Int32 = 0
        try service.urlTestOutbound(tag, testURL: url, timeoutMS: timeoutMS, ret0_: &delay)
        return delay
    }

    public func urlTestGroupJSON(group: String, url: String, timeoutMS: Int32) throws -> Data {
        try service.urlTestGroupJSON(group, testURL: url, timeoutMS: timeoutMS)
    }
}
#endif
