import Foundation

#if os(macOS)
import CFNetwork
#endif

public enum DesktopServiceProbe {
    private static let probeTimeoutSeconds: TimeInterval = 6
    private static let maxConcurrentProbes = 6
    private static let maxRedirects = 5
    private static let maxTraceBytes = 4 * 1024
    private static let maxHTMLSnippetBytes = 48 * 1024
    private static let userAgent =
        "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_0) AppleWebKit/537.36 "
            + "(KHTML, like Gecko) Chrome/134.0.0.0 Safari/537.36"
    private static let aiUnsupportedRegions: Set<String> = [
        "CN", "HK", "MO", "RU", "BY", "IR", "KP", "SY", "CU",
    ]

    public static func parseCloudflareTrace(_ body: String) -> (exitIP: String?, region: String?) {
        var exitIP: String?
        var region: String?
        for line in body.split(whereSeparator: \.isNewline) {
            if line.hasPrefix("ip=") {
                let value = line.dropFirst(3).trimmingCharacters(in: .whitespacesAndNewlines)
                if !value.isEmpty {
                    exitIP = value
                }
            } else if line.hasPrefix("loc=") {
                let value = line.dropFirst(4).trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
                if !value.isEmpty {
                    region = value
                }
            }
        }
        return (exitIP, region)
    }

    public static func classifyResponse(
        kind: ServiceCheckKind,
        statusCode: Int,
        finalURL: String,
        bodySnippet: String,
        latencyMS: Int
    ) -> ServiceProbeClassification {
        let urlLower = finalURL.lowercased()
        let bodyLower = bodySnippet.lowercased()

        switch kind {
        case .reachability204:
            return classifyReachability(statusCode: statusCode, upperBound: 300, latencyMS: latencyMS)
        case .reachability200:
            return classifyReachability(statusCode: statusCode, upperBound: 400, latencyMS: latencyMS)
        case .cloudflareTraceAI:
            return classifyCloudflareTraceAI(
                statusCode: statusCode,
                bodySnippet: bodySnippet,
                latencyMS: latencyMS
            )
        case .geminiWeb:
            return classifyWebRegion(
                statusCode: statusCode,
                urlLower: urlLower,
                bodyLower: bodyLower,
                matchers: WebRegionMatchers(
                    urlMarkers: ["unsupported"],
                    bodyMarkers: ["not available in your country", "unsupported_country"]
                ),
                latencyMS: latencyMS
            )
        case .netflixTitle:
            return classifyNetflixTitle(statusCode: statusCode, latencyMS: latencyMS)
        case .disneyWeb:
            return classifyWebRegion(
                statusCode: statusCode,
                urlLower: urlLower,
                bodyLower: bodyLower,
                matchers: WebRegionMatchers(
                    urlMarkers: ["unavailable"],
                    bodyMarkers: ["not available in your region"]
                ),
                latencyMS: latencyMS
            )
        case .regionText:
            return classifyWebRegion(
                statusCode: statusCode,
                urlLower: urlLower,
                bodyLower: bodyLower,
                matchers: WebRegionMatchers(
                    urlMarkers: ["not-available", "unavailable"],
                    bodyMarkers: [
                        "not available in your country",
                        "not available in your region",
                        "unsupported_country",
                    ]
                ),
                latencyMS: latencyMS
            )
        }
    }

    private static func classifyReachability(
        statusCode: Int,
        upperBound: Int,
        latencyMS: Int
    ) -> ServiceProbeClassification {
        if (200..<upperBound).contains(statusCode) {
            return ServiceProbeClassification(status: .available(latencyMS: latencyMS), region: nil, exitIP: nil)
        }
        return ServiceProbeClassification(status: statusCode == 403 ? .blocked : .failed, region: nil, exitIP: nil)
    }

    private static func classifyCloudflareTraceAI(
        statusCode: Int,
        bodySnippet: String,
        latencyMS: Int
    ) -> ServiceProbeClassification {
        if statusCode == 403 {
            return ServiceProbeClassification(status: .blocked, region: nil, exitIP: nil)
        }
        guard (200..<300).contains(statusCode) else {
            return ServiceProbeClassification(status: .failed, region: nil, exitIP: nil)
        }
        let trace = parseCloudflareTrace(bodySnippet)
        guard let region = trace.region else {
            return ServiceProbeClassification(status: .failed, region: nil, exitIP: nil)
        }
        let status: ServiceProbeStatus = aiUnsupportedRegions.contains(region)
            ? .regionUnsupported
            : .available(latencyMS: latencyMS)
        return ServiceProbeClassification(status: status, region: region, exitIP: trace.exitIP)
    }

    private static func classifyNetflixTitle(statusCode: Int, latencyMS: Int) -> ServiceProbeClassification {
        if statusCode == 200 {
            return ServiceProbeClassification(status: .available(latencyMS: latencyMS), region: nil, exitIP: nil)
        }
        if statusCode == 404 {
            return ServiceProbeClassification(
                status: .originalsOnly(latencyMS: latencyMS),
                region: nil,
                exitIP: nil
            )
        }
        return ServiceProbeClassification(status: statusCode == 403 ? .blocked : .failed, region: nil, exitIP: nil)
    }

    public static func probeSingle(
        spec: ServiceProbeSpec,
        mixedProxyPort: UInt16?
    ) async -> ServiceProbeResult {
        let session = makeProbeSession(mixedProxyPort: mixedProxyPort)
        defer { session.invalidateAndCancel() }
        return await probe(spec: spec, using: session)
    }

    public static func probeAll(mixedProxyPort: UInt16?) async -> [ServiceProbeResult] {
        let session = makeProbeSession(mixedProxyPort: mixedProxyPort)
        defer { session.invalidateAndCancel() }

        async let sharedTrace = fetchSharedCloudflareTrace(using: session)
        let rawResults = await probeBatch(specs: defaultServices, using: session)
        let (fallbackIP, fallbackRegion) = await sharedTrace
        return backfillExitMetadata(
            results: rawResults,
            fallbackIP: fallbackIP,
            fallbackRegion: fallbackRegion
        )
    }

    public static func backfillExitMetadata(
        results: [ServiceProbeResult],
        fallbackIP: String?,
        fallbackRegion: String?
    ) -> [ServiceProbeResult] {
        // Prefer AI-group trace (ChatGPT/Claude) for Gemini so default-exit geolocation never mislabels it.
        let aiMatch = results.first { ($0.id == "chatgpt" || $0.id == "claude") && $0.region != nil }
        return results.map { item in
            guard item.status.supportsExitBackfill, item.id != "bilibili" else { return item }
            var copy = item
            if copy.id == "gemini" {
                if let aiMatch {
                    copy.region = copy.region ?? aiMatch.region
                    copy.exitIP = copy.exitIP ?? aiMatch.exitIP
                }
                return copy
            }
            copy.region = copy.region ?? fallbackRegion
            copy.exitIP = copy.exitIP ?? fallbackIP
            return copy
        }
    }
}

private struct WebRegionMatchers {
    let urlMarkers: [String]
    let bodyMarkers: [String]
}

private extension DesktopServiceProbe {
    static func classifyWebRegion(
        statusCode: Int,
        urlLower: String,
        bodyLower: String,
        matchers: WebRegionMatchers,
        latencyMS: Int
    ) -> ServiceProbeClassification {
        if statusCode == 403 {
            return ServiceProbeClassification(status: .blocked, region: nil, exitIP: nil)
        }
        let blockedByURL = matchers.urlMarkers.contains { urlLower.contains($0) }
        let blockedByBody = matchers.bodyMarkers.contains { bodyLower.contains($0) }
        if blockedByURL || blockedByBody {
            return ServiceProbeClassification(status: .regionUnsupported, region: nil, exitIP: nil)
        }
        if (200..<400).contains(statusCode) {
            return ServiceProbeClassification(status: .available(latencyMS: latencyMS), region: nil, exitIP: nil)
        }
        return ServiceProbeClassification(status: .failed, region: nil, exitIP: nil)
    }

    static func probeBatch(
        specs: [ServiceProbeSpec],
        using session: URLSession
    ) async -> [ServiceProbeResult] {
        var byID: [String: ServiceProbeResult] = [:]
        await withTaskGroup(of: ServiceProbeResult.self) { group in
            var nextIndex = 0
            let limit = min(maxConcurrentProbes, specs.count)
            while nextIndex < limit {
                let spec = specs[nextIndex]
                nextIndex += 1
                group.addTask { await probe(spec: spec, using: session) }
            }
            for await result in group {
                byID[result.id] = result
                if nextIndex < specs.count {
                    let nextSpec = specs[nextIndex]
                    nextIndex += 1
                    group.addTask { await probe(spec: nextSpec, using: session) }
                }
            }
        }
        return specs.map { byID[$0.id] ?? failedResult(for: $0) }
    }

    static func probe(
        spec: ServiceProbeSpec,
        using session: URLSession
    ) async -> ServiceProbeResult {
        guard let url = URL(string: spec.urlString) else {
            return failedResult(for: spec)
        }
        var request = URLRequest(url: url, timeoutInterval: probeTimeoutSeconds)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")

        let start = Date()
        do {
            let (bytes, response) = try await session.bytes(for: request)
            let latencyMS = max(1, Int((Date().timeIntervalSince(start) * 1000).rounded()))
            guard let http = response as? HTTPURLResponse else {
                return failedResult(for: spec)
            }
            let bodyLimit = bodyReadLimit(for: spec.kind)
            let snippet = bodyLimit > 0 ? try await readBoundedUTF8(bytes, maxBytes: bodyLimit) : ""
            let classified = classifyResponse(
                kind: spec.kind,
                statusCode: http.statusCode,
                finalURL: http.url?.absoluteString ?? spec.urlString,
                bodySnippet: snippet,
                latencyMS: latencyMS
            )
            return ServiceProbeResult(
                id: spec.id,
                name: spec.name,
                badge: spec.badge,
                pinnedOnOverview: spec.pinnedOnOverview,
                status: classified.status,
                region: classified.region,
                exitIP: classified.exitIP
            )
        } catch {
            return failedResult(for: spec)
        }
    }

    static func fetchSharedCloudflareTrace(using session: URLSession) async -> (String?, String?) {
        guard let url = URL(string: "https://www.cloudflare.com/cdn-cgi/trace") else {
            return (nil, nil)
        }
        var request = URLRequest(url: url, timeoutInterval: probeTimeoutSeconds)
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        guard let (bytes, response) = try? await session.bytes(for: request),
              let http = response as? HTTPURLResponse,
              (200..<300).contains(http.statusCode),
              let body = try? await readBoundedUTF8(bytes, maxBytes: maxTraceBytes)
        else {
            return (nil, nil)
        }
        return parseCloudflareTrace(body)
    }

    static func readBoundedUTF8(
        _ bytes: URLSession.AsyncBytes,
        maxBytes: Int
    ) async throws -> String {
        var buffer = Data()
        buffer.reserveCapacity(min(maxBytes, 8192))
        for try await byte in bytes {
            buffer.append(byte)
            if buffer.count >= maxBytes {
                break
            }
        }
        if let decoded = String(bytes: buffer, encoding: .utf8) {
            return decoded
        }
        // A byte-cap cut can split a trailing multi-byte UTF-8 sequence; trim up to 3 bytes to decode cleanly.
        for trim in 1...min(3, buffer.count) {
            if let decoded = String(bytes: buffer.dropLast(trim), encoding: .utf8) {
                return decoded
            }
        }
        return ""
    }

    static func bodyReadLimit(for kind: ServiceCheckKind) -> Int {
        switch kind {
        case .reachability204, .reachability200, .netflixTitle:
            return 0
        case .cloudflareTraceAI:
            return maxTraceBytes
        case .geminiWeb, .disneyWeb, .regionText:
            return maxHTMLSnippetBytes
        }
    }

    static func failedResult(for spec: ServiceProbeSpec) -> ServiceProbeResult {
        ServiceProbeResult(
            id: spec.id,
            name: spec.name,
            badge: spec.badge,
            pinnedOnOverview: spec.pinnedOnOverview,
            status: .failed
        )
    }

    static func makeProbeSession(mixedProxyPort: UInt16?) -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = probeTimeoutSeconds
        cfg.timeoutIntervalForResource = probeTimeoutSeconds
        cfg.waitsForConnectivity = false
        cfg.httpMaximumConnectionsPerHost = maxConcurrentProbes
        if let port = mixedProxyPort, port > 0 {
            #if os(macOS)
            cfg.connectionProxyDictionary = [
                kCFNetworkProxiesHTTPEnable as String: 1,
                kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPPort as String: Int(port),
                kCFNetworkProxiesHTTPSEnable as String: 1,
                kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
                kCFNetworkProxiesHTTPSPort as String: Int(port),
            ]
            #else
            cfg.connectionProxyDictionary = [
                "HTTPEnable": 1,
                "HTTPProxy": "127.0.0.1",
                "HTTPPort": Int(port),
                "HTTPSEnable": 1,
                "HTTPSProxy": "127.0.0.1",
                "HTTPSPort": Int(port),
            ]
            #endif
        } else {
            cfg.connectionProxyDictionary = [:]
        }
        let delegate = ServiceProbeRedirectDelegate(maxRedirects: maxRedirects)
        return URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
    }
}

private final class ServiceProbeRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let maxRedirects: Int
    private let lock = NSLock()
    private var countsByTaskID: [Int: Int] = [:]

    init(maxRedirects: Int) {
        self.maxRedirects = maxRedirects
    }

    func urlSession(
        _: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        let taskID = task.taskIdentifier
        lock.lock()
        let nextCount = (countsByTaskID[taskID] ?? 0) + 1
        countsByTaskID[taskID] = nextCount
        lock.unlock()

        let prevScheme = response.url?.scheme?.lowercased() ?? ""
        let nextScheme = request.url?.scheme?.lowercased() ?? ""
        if nextCount > maxRedirects || (prevScheme == "https" && nextScheme != "https") {
            // Cancel the task so a blocked 3xx redirect never gets classified as a reachable 2xx/3xx response.
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(_: URLSession, task: URLSessionTask, didCompleteWithError _: (any Error)?) {
        lock.lock()
        countsByTaskID.removeValue(forKey: task.taskIdentifier)
        lock.unlock()
    }
}
