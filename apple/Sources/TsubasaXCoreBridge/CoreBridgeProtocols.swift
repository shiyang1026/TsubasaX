import Foundation
import TsubasaXShared

public enum CoreMemoryPressureLevel: Int32, Sendable {
    case normal = 0
    case warning = 1
    case critical = 2
}

public enum CoreBridgeError: LocalizedError, Equatable, Sendable {
    case runtimeUnavailable
    case invalidArguments(String)
    case coreFailure(String)

    public var errorDescription: String? {
        switch self {
        case .runtimeUnavailable:
            return "核心库 Libtsubasax.xcframework 未链接"
        case let .invalidArguments(msg):
            return "参数无效：\(msg)"
        case let .coreFailure(msg):
            return msg
        }
    }
}

public protocol CoreRuntimeProvider: Sendable {
    func version() -> String
    func coreVersion() -> String
    func singBoxVersion() -> String
    func deriveTsubasaPSK(password: String) throws -> String
    func validateSRS(data: Data) throws
    func ensureBaselineRulesets(directory: String) throws -> String
    func checkConfig(_ json: String) throws
    func buildCoreProfileJSON(_ requestJSON: String) throws -> String
    func buildDelayProbeProfileJSON(_ requestJSON: String) throws -> String
    func parseTsubasaURIJSON(_ raw: String) throws -> String
    func parseTsubasaSubscriptionJSON(_ data: Data) throws -> String
    func validateTsubasaNodeJSON(_ nodeJSON: String) throws -> String
    func formatTsubasaURIJSON(_ nodeJSON: String) throws -> String
    func validateAndCompileRuleSet(data: Data, format: String) throws -> Data
    func syncRulesetsJSON(_ requestJSON: String) throws -> String
    func deleteCustomRuleset(directory: String, tag: String) throws
    func exportConfigBackupJSON(_ requestJSON: String) throws -> String
    func validateConfigBackupJSON(_ backupJSON: String) throws -> String
    func makeDetachedService(configJSON: String) throws -> any CoreServiceHandle
    func readProcessFootprint() -> UInt64
    func readMemoryStats() -> MemoryStatsSnapshot
    func freeOSMemory()
    func clearCrashOutput()
}

public extension CoreRuntimeProvider {
    func clearCrashOutput() {}

    func readProcessFootprint() -> UInt64 {
        readMemoryStats().processFootprint
    }

    func buildCoreProfileJSON(_: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func buildDelayProbeProfileJSON(_: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func parseTsubasaURIJSON(_: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func parseTsubasaSubscriptionJSON(_: Data) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func validateTsubasaNodeJSON(_: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func formatTsubasaURIJSON(_: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func validateAndCompileRuleSet(data _: Data, format _: String) throws -> Data {
        throw CoreBridgeError.runtimeUnavailable
    }

    func syncRulesetsJSON(_: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func deleteCustomRuleset(directory _: String, tag _: String) throws {
        throw CoreBridgeError.runtimeUnavailable
    }

    func exportConfigBackupJSON(_: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func validateConfigBackupJSON(_: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    func makeDetachedService(configJSON _: String) throws -> any CoreServiceHandle {
        throw CoreBridgeError.runtimeUnavailable
    }
}

public protocol CoreServiceHandle: Sendable {
    func start() throws
    func close() throws
    func closeIdleConnections()
    func handleMemoryPressure(_ level: CoreMemoryPressureLevel)
    func resetNetwork() throws
    func statusSnapshotJSON() throws -> Data
    func groupsSnapshotJSON() throws -> Data
    func connectionsSnapshotJSON(limit: Int32) throws -> Data
    func queryControlRoute(path: String) throws -> Data
    func invokeControlRoute(method: String, path: String, bodyJSON: String) throws -> Data
    func setOutboundMode(_ mode: String) throws
    func selectOutbound(group: String, outbound: String) throws
    func closeConnection(id: String) throws
    func closeAllConnections() throws
    func closeConnectionsByRuleJSON(_ requestJSON: String) throws -> Data
    func tryRuleJSON(domain: String, ip: String, network: String, process: String, port: Int32) throws -> Data
    func dnsDecisionsJSON(limit: Int32) throws -> Data
    func urlTestOutbound(tag: String, url: String, timeoutMS: Int32) throws -> Int32
    func urlTestGroupJSON(group: String, url: String, timeoutMS: Int32) throws -> Data
}

public extension CoreServiceHandle {
    func invokeControlRoute(method: String, path: String, bodyJSON _: String) throws -> Data {
        if method.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() == "GET" {
            return try queryControlRoute(path: path)
        }
        throw CoreBridgeError.coreFailure("当前核心库版本不支持写控制路由操作")
    }

    func closeConnectionsByRuleJSON(_: String) throws -> Data {
        throw CoreBridgeError.runtimeUnavailable
    }

    func tryRuleJSON(
        domain _: String,
        ip _: String,
        network _: String,
        process _: String,
        port _: Int32
    ) throws -> Data {
        throw CoreBridgeError.runtimeUnavailable
    }

    func dnsDecisionsJSON(limit _: Int32) throws -> Data {
        throw CoreBridgeError.runtimeUnavailable
    }
}

public struct UnavailableCoreRuntime: CoreRuntimeProvider {
    public init() {}

    public func version() -> String {
        "tsubasax-core (unavailable)"
    }

    public func coreVersion() -> String {
        "unavailable"
    }

    public func singBoxVersion() -> String {
        "unavailable"
    }

    public func deriveTsubasaPSK(password _: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    public func validateSRS(data _: Data) throws {
        throw CoreBridgeError.runtimeUnavailable
    }

    public func ensureBaselineRulesets(directory _: String) throws -> String {
        throw CoreBridgeError.runtimeUnavailable
    }

    public func checkConfig(_: String) throws {
        throw CoreBridgeError.runtimeUnavailable
    }

    public func readMemoryStats() -> MemoryStatsSnapshot {
        MemoryStatsSnapshot()
    }

    public func freeOSMemory() {}
}

public enum AppMessageRouter {
    public static func handle(
        requestData: Data,
        service: (any CoreServiceHandle)?,
        logBuffer: TsubasaXLogRingBuffer,
        onModeChanged: ((OutboundMode) -> Void)? = nil,
        onSelectionChanged: ((String, String) -> Void)? = nil
    ) -> Data {
        let encoder = AtomicFileStore.makeDefaultEncoder()
        encoder.outputFormatting = [.sortedKeys]
        let decoder = AtomicFileStore.makeDefaultDecoder()

        guard let request = decodeRequest(requestData, decoder: decoder) else {
            return (try? encoder.encode(AppMessageResponse.failure("无效的 IPC 请求载荷"))) ?? Data()
        }

        let callbacks = MessageCallbacks(
            onModeChanged: onModeChanged,
            onSelectionChanged: onSelectionChanged
        )
        let response = execute(
            request: request,
            service: service,
            logBuffer: logBuffer,
            callbacks: callbacks
        )
        return (try? encoder.encode(response)) ?? Data()
    }

    private struct MessageCallbacks {
        let onModeChanged: ((OutboundMode) -> Void)?
        let onSelectionChanged: ((String, String) -> Void)?
    }

    private static func decodeRequest(_ data: Data, decoder: JSONDecoder) -> AppMessageRequest? {
        if data.isEmpty {
            return .status
        }
        return try? decoder.decode(AppMessageRequest.self, from: data)
    }

    private static func execute(
        request: AppMessageRequest,
        service: (any CoreServiceHandle)?,
        logBuffer: TsubasaXLogRingBuffer,
        callbacks: MessageCallbacks
    ) -> AppMessageResponse {
        if request.action == .logs {
            let entries = logBuffer.snapshot(
                sinceSeq: request.sinceSeq ?? 0,
                limit: Int(request.limit ?? 150)
            )
            return .successLogs(entries)
        }
        guard let service else {
            return .failure("核心隧道服务未运行")
        }
        do {
            return try dispatchCoreAction(request: request, service: service, callbacks: callbacks)
        } catch {
            return .failure(TsubasaXLogging.redactText(error.localizedDescription))
        }
    }

    private static let queryValueAllowed: CharacterSet = {
        var set = CharacterSet.urlQueryAllowed
        set.remove(charactersIn: "&=+#")
        return set
    }()

    private static func dispatchCoreAction(
        request: AppMessageRequest,
        service: any CoreServiceHandle,
        callbacks: MessageCallbacks
    ) throws -> AppMessageResponse {
        if let queryReply = try dispatchQueryAction(request: request, service: service) {
            return queryReply
        }
        return try dispatchControlAction(request: request, service: service, callbacks: callbacks)
    }

    private static func dispatchQueryAction(
        request: AppMessageRequest,
        service: any CoreServiceHandle
    ) throws -> AppMessageResponse? {
        switch request.action {
        case .status:
            let data = try service.statusSnapshotJSON()
            return .success(payloadJSON: String(data: data, encoding: .utf8))
        case .groups:
            let data = try service.groupsSnapshotJSON()
            return .success(payloadJSON: String(data: data, encoding: .utf8))
        case .connections:
            let data = try service.connectionsSnapshotJSON(limit: request.limit ?? 200)
            return .success(payloadJSON: String(data: data, encoding: .utf8))
        case .telemetry:
            let routePath = resolveTelemetryRoute(from: request)
            let data = try service.queryControlRoute(path: routePath)
            return .success(payloadJSON: String(data: data, encoding: .utf8))
        case .tryRule:
            let data = try service.tryRuleJSON(
                domain: request.domain ?? "",
                ip: request.ip ?? "",
                network: request.network ?? "tcp",
                process: request.process ?? "",
                port: request.port ?? 443
            )
            return .success(payloadJSON: String(data: data, encoding: .utf8))
        case .dnsDecisions:
            let data = try service.dnsDecisionsJSON(limit: request.limit ?? 64)
            return .success(payloadJSON: String(data: data, encoding: .utf8))
        case .logs:
            return .success()
        default:
            return nil
        }
    }
}

extension AppMessageRouter {
    private static func dispatchControlAction(
        request: AppMessageRequest,
        service: any CoreServiceHandle,
        callbacks: MessageCallbacks
    ) throws -> AppMessageResponse {
        switch request.action {
        case .setMode:
            guard let mode = request.mode, !mode.isEmpty else {
                return .failure("缺少路由模式参数")
            }
            try service.setOutboundMode(mode)
            callbacks.onModeChanged?(OutboundMode.fromClashMode(mode))
            return .success()
        case .selectOutbound:
            guard let group = request.group, let outbound = request.outbound else {
                return .failure("缺少策略组或目标节点参数")
            }
            try service.selectOutbound(group: group, outbound: outbound)
            callbacks.onSelectionChanged?(group, outbound)
            return .success()
        case .closeConnection:
            guard let id = request.connectionID, !id.isEmpty else {
                return .failure("缺少连接 ID")
            }
            try service.closeConnection(id: id)
            return .success()
        case .closeAllConnections:
            try service.closeAllConnections()
            return .success()
        case .closeConnectionsByRule:
            guard let matcherJSON = request.payloadJSON, !matcherJSON.isEmpty else {
                return .failure("缺少规则匹配参数")
            }
            let data = try service.closeConnectionsByRuleJSON(matcherJSON)
            return .success(payloadJSON: String(data: data, encoding: .utf8))
        case .urlTestOutbound:
            return try dispatchURLTestOutbound(request: request, service: service)
        case .urlTestGroup:
            return try dispatchURLTestGroup(request: request, service: service)
        case .resetNetwork:
            try service.resetNetwork()
            return .success()
        case .reclaimMemory:
            service.handleMemoryPressure(.warning)
            return .success()
        case .controlRoute:
            guard let path = request.routePath?.trimmingCharacters(in: .whitespacesAndNewlines),
                  path.hasPrefix("/")
            else {
                return .failure("缺少有效的控制路由路径")
            }
            let method = request.method?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? "GET"
            let data = try service.invokeControlRoute(
                method: method.isEmpty ? "GET" : method,
                path: path,
                bodyJSON: request.payloadJSON ?? ""
            )
            return .success(payloadJSON: String(data: data, encoding: .utf8))
        default:
            return .success()
        }
    }

    private static func dispatchURLTestOutbound(
        request: AppMessageRequest,
        service: any CoreServiceHandle
    ) throws -> AppMessageResponse {
        guard let tag = request.outbound, !tag.isEmpty else {
            return .failure("缺少测速目标节点")
        }
        let delay = try service.urlTestOutbound(
            tag: tag,
            url: request.testURL ?? TsubasaXConstants.defaultURLTest,
            timeoutMS: request.timeoutMS ?? 5000
        )
        return .success(delayMS: delay)
    }

    private static func dispatchURLTestGroup(
        request: AppMessageRequest,
        service: any CoreServiceHandle
    ) throws -> AppMessageResponse {
        guard let group = request.group, !group.isEmpty else {
            return .failure("缺少测速策略组")
        }
        let data = try service.urlTestGroupJSON(
            group: group,
            url: request.testURL ?? TsubasaXConstants.defaultURLTest,
            timeoutMS: request.timeoutMS ?? 5000
        )
        return .success(payloadJSON: String(data: data, encoding: .utf8))
    }

    private static func resolveTelemetryRoute(from request: AppMessageRequest) -> String {
        if let explicit = request.routePath?.trimmingCharacters(in: .whitespacesAndNewlines),
           explicit.hasPrefix("/")
        {
            return explicit
        }
        if let tag = request.tag?.trimmingCharacters(in: .whitespacesAndNewlines),
           !tag.isEmpty,
           let encoded = tag.addingPercentEncoding(withAllowedCharacters: queryValueAllowed)
        {
            return "/tsubasax/tsubasa/telemetry?tag=\(encoded)"
        }
        return "/tsubasax/tsubasa/telemetry"
    }
}
