import Foundation
import TsubasaXShared

#if canImport(Libtsubasax)
import Libtsubasax
#endif

public struct LibtsubasaxDirectSSOTRuntime: CoreRuntimeProvider {
    public init() {}

    public func version() -> String {
        #if canImport(Libtsubasax)
        LibtsubasaxVersion()
        #else
        "tsubasax-core (unavailable)"
        #endif
    }

    public func coreVersion() -> String {
        #if canImport(Libtsubasax)
        LibtsubasaxCoreVersion()
        #else
        "unavailable"
        #endif
    }

    public func singBoxVersion() -> String {
        #if canImport(Libtsubasax)
        LibtsubasaxSingBoxVersion()
        #else
        "unavailable"
        #endif
    }

    public func deriveTsubasaPSK(password: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxDeriveTsubasaPSK(password, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = password
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func validateSRS(data: Data) throws {
        #if canImport(Libtsubasax)
        var err: NSError?
        guard LibtsubasaxValidateSRS(data, &err) else {
            throw err ?? CoreBridgeError.coreFailure("SRS 规则集校验失败")
        }
        #else
        _ = data
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func ensureBaselineRulesets(directory: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxEnsureBaselineRulesets(directory, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = directory
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func checkConfig(_ json: String) throws {
        #if canImport(Libtsubasax)
        var err: NSError?
        guard LibtsubasaxCheckConfig(json, &err) else {
            throw err ?? CoreBridgeError.coreFailure("核心配置校验失败")
        }
        #else
        _ = json
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func buildCoreProfileJSON(_ requestJSON: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxBuildCoreProfileJSON(requestJSON, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = requestJSON
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func buildDelayProbeProfileJSON(_ requestJSON: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxBuildDelayProbeProfileJSON(requestJSON, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = requestJSON
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func parseTsubasaURIJSON(_ raw: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxParseTsubasaURIJSON(raw, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = raw
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func parseTsubasaSubscriptionJSON(_ data: Data) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxParseTsubasaSubscriptionJSON(data, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = data
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func validateTsubasaNodeJSON(_ nodeJSON: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxValidateTsubasaNodeJSON(nodeJSON, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = nodeJSON
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func formatTsubasaURIJSON(_ nodeJSON: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxFormatTsubasaURIJSON(nodeJSON, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = nodeJSON
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func validateAndCompileRuleSet(data: Data, format: String) throws -> Data {
        #if canImport(Libtsubasax)
        var err: NSError?
        guard let compiled = LibtsubasaxValidateAndCompileRuleSet(data, format, &err) else {
            throw err ?? CoreBridgeError.coreFailure("规则集校验与编译失败")
        }
        return compiled
        #else
        _ = (data, format)
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func syncRulesetsJSON(_ requestJSON: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxSyncRulesetsJSON(requestJSON, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = requestJSON
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func deleteCustomRuleset(directory: String, tag: String) throws {
        #if canImport(Libtsubasax)
        var err: NSError?
        guard LibtsubasaxDeleteCustomRuleset(directory, tag, &err) else {
            throw err ?? CoreBridgeError.coreFailure("删除自定义规则集失败")
        }
        #else
        _ = (directory, tag)
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func exportConfigBackupJSON(_ requestJSON: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxExportConfigBackupJSON(requestJSON, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = requestJSON
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func validateConfigBackupJSON(_ backupJSON: String) throws -> String {
        #if canImport(Libtsubasax)
        var err: NSError?
        let result = LibtsubasaxValidateConfigBackupJSON(backupJSON, &err)
        if let err {
            throw err
        }
        return result
        #else
        _ = backupJSON
        throw CoreBridgeError.runtimeUnavailable
        #endif
    }

    public func readMemoryStats() -> MemoryStatsSnapshot {
        #if canImport(Libtsubasax)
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
        #else
        MemoryStatsSnapshot()
        #endif
    }

    public func freeOSMemory() {
        #if canImport(Libtsubasax)
        LibtsubasaxFreeOSMemory()
        #endif
    }

    public func clearCrashOutput() {
        #if canImport(Libtsubasax)
        LibtsubasaxClearCrashOutput()
        #endif
    }
}

public enum CoreSSOTBridge {
    public static var defaultRuntime: any CoreRuntimeProvider {
        #if canImport(Libtsubasax)
        LibtsubasaxDirectSSOTRuntime()
        #else
        UnavailableCoreRuntime()
        #endif
    }

    public static func generateProfile(
        config: AppConfig,
        options: ProfileRenderOptions,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> RenderedCoreProfile {
        let request = CoreSSOTProfileRequest.from(config: config, options: options)
        do {
            return try buildProfile(request: request, runtime: runtime).toRenderedCoreProfile()
        } catch CoreBridgeError.runtimeUnavailable {
            TsubasaXLogging.logger(category: "CoreSSOTBridge").warning(
                "event=ssot_profile_fallback_generator reason=runtime_unavailable"
            )
            return try CoreProfileGenerator.generate(config: config, options: options)
        }
    }

    public static func buildProfile(
        request: CoreSSOTProfileRequest,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> CoreSSOTProfileResponse {
        let requestJSON = try encodeJSONString(request)
        let responseJSON = try runtime.buildCoreProfileJSON(requestJSON)
        return try decodeJSONString(CoreSSOTProfileResponse.self, from: responseJSON)
    }

    public static func buildDelayProbeProfile(
        request: CoreSSOTDelayProbeRequest,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> CoreSSOTProfileResponse {
        let requestJSON = try encodeJSONString(request)
        let responseJSON = try runtime.buildDelayProbeProfileJSON(requestJSON)
        return try decodeJSONString(CoreSSOTProfileResponse.self, from: responseJSON)
    }

    public static func parseURI(
        _ raw: String,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> ParsedTsubasaURI {
        do {
            let responseJSON = try runtime.parseTsubasaURIJSON(raw)
            let dto = try decodeJSONString(CoreSSOTNodeDTO.self, from: responseJSON)
            return dto.toParsedTsubasaURI()
        } catch CoreBridgeError.runtimeUnavailable {
            return try TsubasaURIParser.parseURI(raw)
        }
    }

    public static func parseSubscription(
        _ data: Data,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> [ParsedTsubasaURI] {
        do {
            let responseJSON = try runtime.parseTsubasaSubscriptionJSON(data)
            let decoded = try decodeJSONString(CoreSSOTSubscriptionResponse.self, from: responseJSON)
            return decoded.nodes.map { $0.toParsedTsubasaURI() }
        } catch CoreBridgeError.runtimeUnavailable {
            return try TsubasaURIParser.parseSubscription(data)
        }
    }

    public static func validateNode(
        _ item: ParsedTsubasaURI,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> ParsedTsubasaURI {
        do {
            let requestJSON = try encodeJSONString(CoreSSOTNodeDTO(parsed: item))
            let responseJSON = try runtime.validateTsubasaNodeJSON(requestJSON)
            let dto = try decodeJSONString(CoreSSOTNodeDTO.self, from: responseJSON)
            return dto.toParsedTsubasaURI()
        } catch CoreBridgeError.runtimeUnavailable {
            return try validateNodeFallback(item)
        }
    }

    public static func formatURI(
        _ item: ParsedTsubasaURI,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> String {
        do {
            let requestJSON = try encodeJSONString(CoreSSOTNodeDTO(parsed: item))
            let responseJSON = try runtime.formatTsubasaURIJSON(requestJSON)
            let decoded = try decodeJSONString(CoreSSOTFormatURIResponse.self, from: responseJSON)
            return decoded.uri
        } catch CoreBridgeError.runtimeUnavailable {
            return TsubasaURIParser.formatURI(item)
        }
    }

    public static func syncRulesets(
        request: CoreSSOTRulesetSyncRequest,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> CoreSSOTRulesetSyncResponse {
        let requestJSON = try encodeJSONString(request)
        let responseJSON = try runtime.syncRulesetsJSON(requestJSON)
        let decoder = AtomicFileStore.makeDefaultDecoder()
        guard let data = responseJSON.data(using: .utf8) else {
            throw CoreBridgeError.coreFailure("规则集同步响应 UTF-8 解码失败")
        }
        do {
            return try decoder.decode(CoreSSOTRulesetSyncResponse.self, from: data)
        } catch {
            throw CoreBridgeError.coreFailure("规则集同步响应解析失败：\(error.localizedDescription)")
        }
    }

    public static func exportConfigBackup(
        request: CoreSSOTBackupExportRequest,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> String {
        let requestJSON = try encodeJSONString(request)
        return try runtime.exportConfigBackupJSON(requestJSON)
    }

    public static func validateConfigBackup(
        _ backupJSON: String,
        runtime: any CoreRuntimeProvider = defaultRuntime
    ) throws -> CoreSSOTBackupValidationResult {
        let responseJSON = try runtime.validateConfigBackupJSON(backupJSON)
        return try decodeJSONString(CoreSSOTBackupValidationResult.self, from: responseJSON)
    }

    private static func validateNodeFallback(_ item: ParsedTsubasaURI) throws -> ParsedTsubasaURI {
        try TsubasaURIParser.validate(item)
        let normalizedServer = try TsubasaURIParser.normalizeHostPortStrict(item.server)
        let normalizedPin = try TsubasaURIParser.normalizeTLSPin(item.pin)
        let normalizedTransport = item.transport.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let effectiveTransport = normalizedTransport.isEmpty ? "udp" : normalizedTransport
        let normalizedLook = item.look.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedHello = normalizedLook.isEmpty
            ? ""
            : item.hello.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let normalizedIP = try TsubasaURIParser.normalizeAssignedIP(item.ip)
        let normalizedSNI = item.sni.trimmingCharacters(in: .whitespacesAndNewlines)
        let trimmedName = item.name.trimmingCharacters(in: .whitespacesAndNewlines)
        let normalizedObfsPrefix: String
        if item.obfs {
            let prefix = item.obfsPrefix.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            switch prefix {
            case "", "none", "tls":
                normalizedObfsPrefix = prefix
            default:
                throw TsubasaURIError.unsupportedObfs(item.obfsPrefix)
            }
        } else {
            normalizedObfsPrefix = ""
        }
        return ParsedTsubasaURI(
            name: trimmedName.isEmpty ? normalizedServer : trimmedName,
            server: normalizedServer,
            password: item.password,
            transport: effectiveTransport,
            obfs: item.obfs,
            obfsPrefix: normalizedObfsPrefix,
            sni: normalizedSNI,
            pin: normalizedPin,
            look: normalizedLook,
            hello: normalizedHello,
            ip: normalizedIP,
            via: item.via,
            also: item.also
        )
    }

    private static func encodeJSONString(_ value: some Encodable) throws -> String {
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
        let data = try encoder.encode(value)
        guard let json = String(data: data, encoding: .utf8) else {
            throw CoreBridgeError.invalidArguments("SSOT 请求 UTF-8 编码失败")
        }
        return json
    }

    private static func decodeJSONString<T: Decodable>(_ type: T.Type, from raw: String) throws -> T {
        guard let data = raw.data(using: .utf8) else {
            throw CoreBridgeError.coreFailure("SSOT 响应 UTF-8 解码失败")
        }
        do {
            return try JSONDecoder().decode(type, from: data)
        } catch {
            throw CoreBridgeError.coreFailure("SSOT 响应 JSON 解析失败：\(error.localizedDescription)")
        }
    }
}
