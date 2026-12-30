import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

#if canImport(Libtsubasax)
import Libtsubasax

public final class LiveLibtsubasaxRuntime: CoreRuntimeProvider, @unchecked Sendable {
    public init() {}

    public func configure(
        paths: TsubasaXContainerPaths,
        memoryLimitBytes: Int64? = nil,
        crashLogPath: String? = nil
    ) throws {
        let options = LibtsubasaxSetupOptions()
        options.basePath = paths.privateRoot.path
        options.workingPath = paths.extensionWorkingDirectory.path
        options.tempPath = paths.extensionTempDirectory.path
        if let memoryLimitBytes {
            options.memoryLimitBytes = memoryLimitBytes
        }
        if let crashLogPath, !crashLogPath.isEmpty {
            options.crashLogPath = crashLogPath
        }
        var err: NSError?
        guard LibtsubasaxSetup(options, &err) else {
            throw err ?? CoreBridgeError.coreFailure("LibtsubasaxSetup 失败")
        }
    }

    public func version() -> String {
        LibtsubasaxVersion()
    }

    public func coreVersion() -> String {
        LibtsubasaxCoreVersion()
    }

    public func singBoxVersion() -> String {
        LibtsubasaxSingBoxVersion()
    }

    public func deriveTsubasaPSK(password: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxDeriveTsubasaPSK(password, &err)
        if let err {
            throw err
        }
        return result
    }

    public func validateSRS(data: Data) throws {
        var err: NSError?
        guard LibtsubasaxValidateSRS(data, &err) else {
            throw err ?? CoreBridgeError.coreFailure("SRS 规则集校验失败")
        }
    }

    public func ensureBaselineRulesets(directory: String) throws -> String {
        var err: NSError?
        let manifest = LibtsubasaxEnsureBaselineRulesets(directory, &err)
        if let err {
            throw err
        }
        return manifest
    }

    public func checkConfig(_ json: String) throws {
        var err: NSError?
        guard LibtsubasaxCheckConfig(json, &err) else {
            throw err ?? CoreBridgeError.coreFailure("核心配置校验失败")
        }
    }

    public func buildCoreProfileJSON(_ requestJSON: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxBuildCoreProfileJSON(requestJSON, &err)
        if let err {
            throw err
        }
        return result
    }

    public func buildDelayProbeProfileJSON(_ requestJSON: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxBuildDelayProbeProfileJSON(requestJSON, &err)
        if let err {
            throw err
        }
        return result
    }

    public func parseTsubasaURIJSON(_ raw: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxParseTsubasaURIJSON(raw, &err)
        if let err {
            throw err
        }
        return result
    }

    public func parseTsubasaSubscriptionJSON(_ data: Data) throws -> String {
        var err: NSError?
        let result = LibtsubasaxParseTsubasaSubscriptionJSON(data, &err)
        if let err {
            throw err
        }
        return result
    }

    public func validateTsubasaNodeJSON(_ nodeJSON: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxValidateTsubasaNodeJSON(nodeJSON, &err)
        if let err {
            throw err
        }
        return result
    }

    public func formatTsubasaURIJSON(_ nodeJSON: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxFormatTsubasaURIJSON(nodeJSON, &err)
        if let err {
            throw err
        }
        return result
    }

    public func validateAndCompileRuleSet(data: Data, format: String) throws -> Data {
        var err: NSError?
        guard let compiled = LibtsubasaxValidateAndCompileRuleSet(data, format, &err) else {
            throw err ?? CoreBridgeError.coreFailure("规则集校验与编译失败")
        }
        return compiled
    }

    public func syncRulesetsJSON(_ requestJSON: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxSyncRulesetsJSON(requestJSON, &err)
        if let err {
            throw err
        }
        return result
    }

    public func deleteCustomRuleset(directory: String, tag: String) throws {
        var err: NSError?
        guard LibtsubasaxDeleteCustomRuleset(directory, tag, &err) else {
            throw err ?? CoreBridgeError.coreFailure("删除自定义规则集失败")
        }
    }

    public func exportConfigBackupJSON(_ requestJSON: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxExportConfigBackupJSON(requestJSON, &err)
        if let err {
            throw err
        }
        return result
    }

    public func validateConfigBackupJSON(_ backupJSON: String) throws -> String {
        var err: NSError?
        let result = LibtsubasaxValidateConfigBackupJSON(backupJSON, &err)
        if let err {
            throw err
        }
        return result
    }

    public func makeDetachedService(configJSON: String) throws -> any CoreServiceHandle {
        var err: NSError?
        guard let boxService = LibtsubasaxNewService(configJSON, nil, &err) else {
            throw err ?? CoreBridgeError.coreFailure("创建离线测速核心服务失败")
        }
        return LiveLibtsubasaxServiceHandle(service: boxService)
    }

    public func readProcessFootprint() -> UInt64 {
        UInt64(max(0, LibtsubasaxReadProcessFootprint()))
    }

    public func readMemoryStats() -> MemoryStatsSnapshot {
        guard let raw = LibtsubasaxReadMemoryStats() else {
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
        LibtsubasaxFreeOSMemory()
    }

    public func clearCrashOutput() {
        LibtsubasaxClearCrashOutput()
    }
}

public final class LiveLibtsubasaxServiceHandle: CoreServiceHandle, @unchecked Sendable {
    private let service: LibtsubasaxBoxService

    public init(service: LibtsubasaxBoxService) {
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

    public func invokeControlRoute(method: String, path: String, bodyJSON: String) throws -> Data {
        try service.invokeControlRoute(method, pathAndQuery: path, bodyJSON: bodyJSON)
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

    public func closeConnectionsByRuleJSON(_ requestJSON: String) throws -> Data {
        try service.close(matchingConnectionsJSON: requestJSON)
    }

    public func tryRuleJSON(
        domain: String,
        ip: String,
        network: String,
        process: String,
        port: Int32
    ) throws -> Data {
        try service.tryRuleJSON(domain, ip: ip, network: network, process: process, port: port)
    }

    public func dnsDecisionsJSON(limit: Int32) throws -> Data {
        try service.dnsDecisionsJSON(limit)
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
