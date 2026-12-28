import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

public final class ControlAPIClient: Sendable {
    public let credentials: ControlAPICredentials
    public let baseURL: URL
    public let wsBaseURL: URL
    private let bearerToken: String
    private let httpSession: URLSession
    private let wsSession: URLSession

    public init(credentials: ControlAPICredentials) throws {
        let trimmed = credentials.addr.trimmingCharacters(in: .whitespacesAndNewlines)
            .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let httpRaw = trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://")
            ? trimmed
            : "http://\(trimmed)"
        let wsRaw = httpRaw
            .replacingOccurrences(of: "http://", with: "ws://", options: .anchored)
            .replacingOccurrences(of: "https://", with: "wss://", options: .anchored)

        guard let httpURL = URL(string: httpRaw), let wsURL = URL(string: wsRaw) else {
            throw ControlAPIError.invalidURL(credentials.addr)
        }
        self.credentials = credentials
        baseURL = httpURL
        wsBaseURL = wsURL
        bearerToken = credentials.bearerToken

        // Bypass macOS System Proxy unconditionally so loopback Control API requests never loop.
        // Separate HTTP and WebSocket sessions so long-lived streams are never killed by resource timeouts.
        let httpCfg = URLSessionConfiguration.ephemeral
        httpCfg.connectionProxyDictionary = [:]
        httpCfg.timeoutIntervalForRequest = 10
        httpCfg.timeoutIntervalForResource = 90
        httpCfg.waitsForConnectivity = false
        httpCfg.httpMaximumConnectionsPerHost = 8
        httpSession = URLSession(configuration: httpCfg)

        let wsCfg = URLSessionConfiguration.ephemeral
        wsCfg.connectionProxyDictionary = [:]
        wsCfg.waitsForConnectivity = false
        wsSession = URLSession(configuration: wsCfg)
    }

    deinit {
        httpSession.invalidateAndCancel()
        wsSession.invalidateAndCancel()
    }

    public func fetchTrafficHistory() async throws -> TrafficHistorySnapshot {
        let data = try await request(method: "GET", path: "/tsubasax/traffic-history")
        return try decode(TrafficHistorySnapshot.self, from: data)
    }

    public func fetchGroups() async throws -> [GroupSnapshotInfo] {
        let data = try await request(method: "GET", path: "/tsubasax/groups")
        return try decode(GroupsSnapshotEnvelope.self, from: data).groups
    }

    public var metricsEndpointURLString: String {
        let cleanBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "\(cleanBase)/metrics"
    }

    public func selectGroupMember(groupTag: String, memberTag: String) async throws {
        let encoded = encodePathSegment(groupTag)
        let body = try JSONEncoder().encode(["name": memberTag])
        _ = try await request(method: "PUT", path: "/proxies/\(encoded)", body: body)
    }

    public func switchSelectorMember(
        _ switchRequest: SelectorSwitchRequest
    ) async throws -> SelectorSwitchResponse {
        let body = try JSONEncoder().encode(switchRequest)
        let timeoutSec = max(10, TimeInterval(switchRequest.timeoutMS ?? 5000) / 1000.0 + 3.0)
        let (data, statusCode) = try await rawRequest(
            method: "POST",
            path: "/tsubasax/selector/switch",
            body: body,
            timeout: timeoutSec
        )
        if statusCode == 404 || statusCode == 405 {
            throw ControlAPIError.httpStatus(code: statusCode, body: "selector switch route unavailable")
        }
        if (200...299).contains(statusCode) {
            return try decode(SelectorSwitchResponse.self, from: data)
        }
        // Core may return 502/503 with a structured SelectorSwitchResponse when prewarm fails.
        if let structured = try? JSONDecoder().decode(SelectorSwitchResponse.self, from: data),
           !structured.switched
        {
            return structured
        }
        let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let safeBody = TsubasaXLogging.redactText(extractErrorMessage(from: data) ?? rawText)
        throw ControlAPIError.httpStatus(code: statusCode, body: safeBody)
    }

    public func testProxyDelay(proxyName: String, testURL: String, timeoutMS: Int = 5000) async throws -> Int {
        struct DelayResponse: Decodable { let delay: Int }
        let encoded = encodePathSegment(proxyName)
        let query = [
            URLQueryItem(name: "url", value: testURL),
            URLQueryItem(name: "timeout", value: String(timeoutMS)),
        ]
        let data = try await request(method: "GET", path: "/proxies/\(encoded)/delay", queryItems: query)
        return try decode(DelayResponse.self, from: data).delay
    }

    public func testNodesConcurrently(
        nodeNames: [String],
        testURL: String,
        timeoutMS: Int = 5000,
        maxConcurrency: Int = 6
    ) async -> [String: Int?] {
        guard !nodeNames.isEmpty else { return [:] }
        return await withTaskGroup(of: (String, Int?).self) { group in
            var results: [String: Int?] = [:]
            var nextIndex = 0
            let limit = max(1, min(maxConcurrency, nodeNames.count))

            while nextIndex < limit {
                let name = nodeNames[nextIndex]
                nextIndex += 1
                group.addTask {
                    let delay = try? await self.testProxyDelay(
                        proxyName: name,
                        testURL: testURL,
                        timeoutMS: timeoutMS
                    )
                    return (name, delay)
                }
            }

            for await (name, delay) in group {
                results[name] = delay
                if nextIndex < nodeNames.count {
                    let nextName = nodeNames[nextIndex]
                    nextIndex += 1
                    group.addTask {
                        let nextDelay = try? await self.testProxyDelay(
                            proxyName: nextName,
                            testURL: testURL,
                            timeoutMS: timeoutMS
                        )
                        return (nextName, nextDelay)
                    }
                }
            }
            return results
        }
    }

    public func fetchTsubasaTelemetry(tag: String? = nil) async throws -> [TsubasaOutboundTelemetry] {
        var query: [URLQueryItem] = []
        if let tag, !tag.isEmpty {
            query.append(URLQueryItem(name: "tag", value: tag))
        }
        let data = try await request(method: "GET", path: "/tsubasax/tsubasa/telemetry", queryItems: query)
        return try decode(TsubasaTelemetryEnvelope.self, from: data).outbounds
    }

    public func patchOutboundMode(_ mode: OutboundMode) async throws {
        let body = try JSONEncoder().encode(["mode": mode.clashModeName])
        _ = try await request(method: "PATCH", path: "/configs", body: body)
    }

    public func fetchConnections() async throws -> DesktopConnectionsSnapshot {
        let data = try await request(method: "GET", path: "/connections")
        return try decode(DesktopConnectionsSnapshot.self, from: data)
    }

    public func closeConnection(id: String) async throws {
        let encoded = encodePathSegment(id)
        _ = try await request(method: "DELETE", path: "/connections/\(encoded)")
    }

    public func closeAllConnections() async throws {
        _ = try await request(method: "DELETE", path: "/connections")
    }

    public func closeConnectionsByRule(
        _ matcher: ConnectionRuleMatcher
    ) async throws -> CloseConnectionsByRuleResponse {
        let body = try JSONEncoder().encode(matcher)
        let data = try await request(method: "POST", path: "/tsubasax/connections/close-by-rule", body: body)
        return try decode(CloseConnectionsByRuleResponse.self, from: data)
    }

    public func tryRule(
        domain: String? = nil,
        ip: String? = nil,
        port: Int = 443,
        network: String = "tcp",
        process: String? = nil
    ) async throws -> RuleTryResult {
        var query: [URLQueryItem] = []
        if let domain, !domain.isEmpty {
            query.append(URLQueryItem(name: "domain", value: domain))
        }
        if let ip, !ip.isEmpty {
            query.append(URLQueryItem(name: "ip", value: ip))
        }
        if port > 0 {
            query.append(URLQueryItem(name: "port", value: String(port)))
        }
        if !network.isEmpty {
            query.append(URLQueryItem(name: "network", value: network))
        }
        if let process, !process.isEmpty {
            query.append(URLQueryItem(name: "process", value: process))
        }
        let data = try await request(method: "GET", path: "/tsubasax/rules/try", queryItems: query)
        return try decode(RuleTryResult.self, from: data)
    }

    public func fetchDNSDecisions(limit: Int? = nil, query filter: String? = nil) async throws -> DNSDecisionsSnapshot {
        var items: [URLQueryItem] = []
        if let limit, limit > 0 {
            items.append(URLQueryItem(name: "limit", value: String(limit)))
        }
        if let filter {
            let trimmed = filter.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                items.append(URLQueryItem(name: "q", value: trimmed))
            }
        }
        let data = try await request(method: "GET", path: "/tsubasax/dns/decisions", queryItems: items)
        return try decode(DNSDecisionsSnapshot.self, from: data, decoder: AtomicFileStore.makeDefaultDecoder())
    }

    public func clearDNSDecisions() async throws {
        _ = try await request(method: "DELETE", path: "/tsubasax/dns/decisions")
    }

    public func syncRulesets(_ syncRequest: CoreSSOTRulesetSyncRequest) async throws -> DesktopRulesetSyncResponse {
        let body = try JSONEncoder().encode(syncRequest)
        let data = try await request(
            method: "POST",
            path: "/tsubasax/rulesets/sync",
            body: body,
            timeout: 90
        )
        return try decode(DesktopRulesetSyncResponse.self, from: data)
    }

    public func deleteCustomRuleset(tag: String) async throws {
        let query = [URLQueryItem(name: "tag", value: tag)]
        _ = try await request(method: "DELETE", path: "/tsubasax/rulesets", queryItems: query)
    }

    public func fetchRulesets() async throws -> CoreRulesetsSnapshot {
        let data = try await request(method: "GET", path: "/tsubasax/rulesets")
        return try decode(CoreRulesetsSnapshot.self, from: data)
    }

    public func updateRulesets(tag: String? = nil) async throws -> CoreRulesetsSnapshot {
        struct SingleEnvelope: Decodable { let ruleset: CoreRulesetRecord }
        var query: [URLQueryItem] = []
        if let tag, !tag.isEmpty {
            query.append(URLQueryItem(name: "tag", value: tag))
        }
        let data = try await request(
            method: "POST",
            path: "/tsubasax/rulesets/update",
            queryItems: query,
            timeout: 90
        )
        if let tag, !tag.isEmpty, let single = try? JSONDecoder().decode(SingleEnvelope.self, from: data) {
            return CoreRulesetsSnapshot(cadence: "", rulesets: [single.ruleset])
        }
        return try decode(CoreRulesetsSnapshot.self, from: data)
    }

    public func streamTraffic() -> AsyncThrowingStream<LiveTrafficTick, any Error> {
        streamWebSocket(path: "/traffic", queryItems: [], as: LiveTrafficTick.self)
    }

    public func streamLogs(level: String) -> AsyncThrowingStream<StreamLogEvent, any Error> {
        let normalized = level.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let query = [URLQueryItem(name: "level", value: normalized.isEmpty ? "info" : normalized)]
        return streamWebSocket(path: "/logs", queryItems: query, as: StreamLogEvent.self)
    }
}

extension ControlAPIClient {
    private func streamWebSocket<T: Decodable & Sendable>(
        path: String,
        queryItems: [URLQueryItem],
        as type: T.Type
    ) -> AsyncThrowingStream<T, any Error> {
        AsyncThrowingStream { continuation in
            guard var components = URLComponents(
                url: wsBaseURL.appendingPathComponent(path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))),
                resolvingAgainstBaseURL: false
            ) else {
                continuation.finish(throwing: ControlAPIError.invalidURL(path))
                return
            }
            var items = [URLQueryItem(name: "token", value: bearerToken)]
            items.append(contentsOf: queryItems)
            components.queryItems = items
            guard let url = components.url else {
                continuation.finish(throwing: ControlAPIError.invalidURL(path))
                return
            }

            var req = URLRequest(url: url)
            req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
            let wsTask = wsSession.webSocketTask(with: req)
            wsTask.resume()

            let receiveTask = Task {
                let decoder = JSONDecoder()
                do {
                    while !Task.isCancelled {
                        let message = try await wsTask.receive()
                        let payload: Data? = switch message {
                        case let .string(text):
                            Data(text.utf8)
                        case let .data(raw):
                            raw
                        @unknown default:
                            nil
                        }
                        if let payload, let decoded = try? decoder.decode(type, from: payload) {
                            continuation.yield(decoded)
                        }
                    }
                    wsTask.cancel(with: .normalClosure, reason: nil)
                    continuation.finish()
                } catch {
                    wsTask.cancel(with: .normalClosure, reason: nil)
                    if Task.isCancelled {
                        continuation.finish()
                    } else {
                        continuation.finish(throwing: error)
                    }
                }
            }

            continuation.onTermination = { _ in
                receiveTask.cancel()
                wsTask.cancel(with: .normalClosure, reason: nil)
            }
        }
    }

    private func request(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        timeout: TimeInterval = 10
    ) async throws -> Data {
        let (data, statusCode) = try await rawRequest(
            method: method,
            path: path,
            queryItems: queryItems,
            body: body,
            timeout: timeout
        )
        guard (200...299).contains(statusCode) else {
            let rawText = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            let safeBody = TsubasaXLogging.redactText(extractErrorMessage(from: data) ?? rawText)
            throw ControlAPIError.httpStatus(code: statusCode, body: safeBody)
        }
        return data
    }

    private func rawRequest(
        method: String,
        path: String,
        queryItems: [URLQueryItem] = [],
        body: Data? = nil,
        timeout: TimeInterval = 10
    ) async throws -> (Data, Int) {
        let cleanBase = baseURL.absoluteString.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let fullRaw = "\(cleanBase)\(path)"
        guard var components = URLComponents(string: fullRaw) else {
            throw ControlAPIError.invalidURL(fullRaw)
        }
        if !queryItems.isEmpty {
            components.queryItems = queryItems
        }
        guard let url = components.url else {
            throw ControlAPIError.invalidURL(fullRaw)
        }

        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = method
        req.setValue("Bearer \(bearerToken)", forHTTPHeaderField: "Authorization")
        if let body {
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await httpSession.data(for: req)
        } catch {
            throw ControlAPIError.transport(error.localizedDescription)
        }

        guard let http = response as? HTTPURLResponse else {
            throw ControlAPIError.transport("非 HTTP 响应")
        }
        return (data, http.statusCode)
    }

    private func extractErrorMessage(from data: Data) -> String? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        for key in ["error", "message"] {
            if let value = obj[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty {
                    return trimmed
                }
            }
        }
        return nil
    }

    private func decode<T: Decodable>(
        _ type: T.Type,
        from data: Data,
        decoder: JSONDecoder = JSONDecoder()
    ) throws -> T {
        do {
            return try decoder.decode(type, from: data)
        } catch {
            throw ControlAPIError.decodingFailed(error.localizedDescription)
        }
    }

    private func encodePathSegment(_ segment: String) -> String {
        var allowed = CharacterSet.urlPathAllowed
        allowed.remove(charactersIn: "/?#%+")
        return segment.addingPercentEncoding(withAllowedCharacters: allowed) ?? segment
    }
}

extension ControlAPIClient: MeshControlTransport {
    public func makeMeshClient() -> MeshControlClient {
        MeshControlClient(transport: self)
    }

    public func sendMeshControl(method: String, path: String, body: Data?) async throws -> Data {
        let (data, statusCode) = try await rawRequest(
            method: method,
            path: path,
            body: body,
            timeout: 15
        )
        guard (200...299).contains(statusCode) else {
            throw MeshControlErrorParser.parseHTTPResponse(statusCode: statusCode, data: data)
        }
        return data
    }
}
