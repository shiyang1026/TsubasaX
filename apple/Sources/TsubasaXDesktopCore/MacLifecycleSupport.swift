import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

public enum ShellProxyExporter {
    public static func exportCommand(
        mixedAddr: String,
        format: ShellExportFormat
    ) -> String {
        let trimmed = mixedAddr.trimmingCharacters(in: .whitespacesAndNewlines)
        let effective = trimmed.isEmpty ? "127.0.0.1:7890" : trimmed
        switch format {
        case .zshBash:
            return "export https_proxy=http://\(effective) "
                + "http_proxy=http://\(effective) "
                + "all_proxy=socks5://\(effective)"
        case .fish:
            return "set -gx https_proxy http://\(effective); "
                + "set -gx http_proxy http://\(effective); "
                + "set -gx all_proxy socks5://\(effective)"
        }
    }
}

public enum MacAppLocationKind: Sendable, Equatable {
    case applications
    case mountedDMG
    case appTranslocation
    case downloads
    case other
}

public enum MacAppPathValidator {
    public static func classify(bundlePath: String, homeDirectory: String = NSHomeDirectory()) -> MacAppLocationKind {
        let normalized = URL(fileURLWithPath: bundlePath).standardizedFileURL.path
        if normalized.contains("/AppTranslocation/") {
            return .appTranslocation
        }
        if normalized.hasPrefix("/Volumes/") {
            return .mountedDMG
        }
        let userApps = URL(fileURLWithPath: homeDirectory).appendingPathComponent("Applications").path
        if normalized.hasPrefix("/Applications/") || normalized.hasPrefix("\(userApps)/") {
            return .applications
        }
        let downloads = URL(fileURLWithPath: homeDirectory).appendingPathComponent("Downloads").path
        if normalized.hasPrefix("\(downloads)/") {
            return .downloads
        }
        return .other
    }

    public static func shouldPromptMoveToApplications(
        bundlePath: String,
        homeDirectory: String = NSHomeDirectory()
    ) -> Bool {
        switch classify(bundlePath: bundlePath, homeDirectory: homeDirectory) {
        case .mountedDMG, .appTranslocation, .downloads:
            return true
        case .applications, .other:
            return false
        }
    }
}

public enum MacNavigationTab: String, CaseIterable, Identifiable, Sendable, Hashable {
    case overview
    case policies
    case machines
    case rules
    case connections
    case logs

    public var id: String {
        rawValue
    }

    public var title: String {
        switch self {
        case .overview: return "概览"
        case .policies: return "策略"
        case .machines: return "设备"
        case .rules: return "规则"
        case .connections: return "连接"
        case .logs: return "日志"
        }
    }

    public var symbolName: String {
        switch self {
        case .overview: return "gauge.with.dots.needle.33percent"
        case .policies: return "square.stack.3d.up"
        case .machines: return "desktopcomputer.and.iphone"
        case .rules: return "arrow.triangle.branch"
        case .connections: return "point.3.connected.trianglepath.dotted"
        case .logs: return "text.alignleft"
        }
    }
}

public struct MacPollingVisibility: Sendable, Equatable {
    public let isCoreRunning: Bool
    public let isMainWindowVisible: Bool
    public let activeTab: MacNavigationTab
    public let isMenuBarPopoverOpen: Bool
    public let showMenuBarSpeed: Bool
    public let isLowPowerMode: Bool
    public let isSystemAsleep: Bool

    public init(
        isCoreRunning: Bool,
        isMainWindowVisible: Bool,
        activeTab: MacNavigationTab,
        isMenuBarPopoverOpen: Bool,
        showMenuBarSpeed: Bool,
        isLowPowerMode: Bool,
        isSystemAsleep: Bool
    ) {
        self.isCoreRunning = isCoreRunning
        self.isMainWindowVisible = isMainWindowVisible
        self.activeTab = activeTab
        self.isMenuBarPopoverOpen = isMenuBarPopoverOpen
        self.showMenuBarSpeed = showMenuBarSpeed
        self.isLowPowerMode = isLowPowerMode
        self.isSystemAsleep = isSystemAsleep
    }
}

public struct MacSubscriptionPlan: Sendable, Equatable {
    public let connectTrafficStream: Bool
    public let connectLogStream: Bool
    public let connectionsPollIntervalMS: Int?
    public let telemetryPollIntervalMS: Int?
    public let groupsPollIntervalMS: Int?
    public let meshPollIntervalMS: Int?

    public static let idle = MacSubscriptionPlan(
        connectTrafficStream: false,
        connectLogStream: false,
        connectionsPollIntervalMS: nil,
        telemetryPollIntervalMS: nil,
        groupsPollIntervalMS: nil,
        meshPollIntervalMS: nil
    )

    public var hasAnyLiveWork: Bool {
        connectTrafficStream
            || connectLogStream
            || connectionsPollIntervalMS != nil
            || telemetryPollIntervalMS != nil
            || groupsPollIntervalMS != nil
            || meshPollIntervalMS != nil
    }
}

// Strict zero-idle wakeup scheduler: tears down every WebSocket and timer whenever the
// app is hidden/occluded and menu bar speed readout is off, or when the Mac sleeps.
public enum MacPollingCoordinator {
    public static func plan(for state: MacPollingVisibility) -> MacSubscriptionPlan {
        guard state.isCoreRunning, !state.isSystemAsleep else {
            return .idle
        }
        let needsTraffic = state.isMenuBarPopoverOpen
            || state.showMenuBarSpeed
            || (state.isMainWindowVisible && state.activeTab == .overview)

        let needsLogs = state.isMainWindowVisible && state.activeTab == .logs

        let connectionsMS: Int? = if state.isMainWindowVisible, state.activeTab == .connections {
            state.isLowPowerMode ? 3000 : 1500
        } else if state.isMainWindowVisible, state.activeTab == .overview {
            state.isLowPowerMode ? 5000 : 2500
        } else {
            nil
        }

        let telemetryMS: Int? = if state.isMainWindowVisible, state.activeTab == .overview {
            state.isLowPowerMode ? 5000 : 2500
        } else {
            nil
        }

        let groupsMS: Int? = if state.isMainWindowVisible, state.activeTab == .policies {
            state.isLowPowerMode ? 10000 : 5000
        } else {
            nil
        }

        let meshMS: Int? = if state.isMainWindowVisible, state.activeTab == .machines {
            state.isLowPowerMode ? 6000 : 3000
        } else {
            nil
        }

        return MacSubscriptionPlan(
            connectTrafficStream: needsTraffic,
            connectLogStream: needsLogs,
            connectionsPollIntervalMS: connectionsMS,
            telemetryPollIntervalMS: telemetryMS,
            groupsPollIntervalMS: groupsMS,
            meshPollIntervalMS: meshMS
        )
    }
}

public enum SubscriptionFetchResult: Sendable, Equatable {
    case notModified(userInfo: SubscriptionUserInfo?)
    case updated(nodes: [ParsedTsubasaURI], etag: String?, userInfo: SubscriptionUserInfo?)
}

public enum SubscriptionFetchError: LocalizedError, Sendable {
    case invalidURL(String)
    case insecureRedirect
    case tooManyRedirects
    case httpError(Int)
    case bodyTooLarge
    case transport(String)

    public var errorDescription: String? {
        switch self {
        case .invalidURL:
            return "订阅地址无效，请输入有效的 http 或 https 链接"
        case .insecureRedirect:
            return "拒绝从 HTTPS 降级重定向至 HTTP"
        case .tooManyRedirects:
            return "订阅重定向次数过多"
        case let .httpError(code):
            return "订阅拉取失败（HTTP \(code)）"
        case .bodyTooLarge:
            return "订阅响应体超过 4 MiB 上限"
        case let .transport(reason):
            return "订阅请求失败：\(TsubasaXLogging.redactText(reason))"
        }
    }
}

public enum SubscriptionFetcher {
    public static func fetch(
        rawURL: String,
        etag: String? = nil,
        timeoutSeconds: TimeInterval = 15,
        ssotRuntime: (any CoreRuntimeProvider)? = nil
    ) async throws -> SubscriptionFetchResult {
        let trimmed = rawURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https",
              let host = url.host,
              !host.isEmpty
        else {
            throw SubscriptionFetchError.invalidURL("")
        }

        let delegate = StrictRedirectDelegate(initialHTTPS: scheme == "https")
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeoutSeconds
        cfg.timeoutIntervalForResource = timeoutSeconds
        if host == "127.0.0.1" || host == "localhost" || host == "::1" {
            cfg.connectionProxyDictionary = [:]
        }
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        defer { session.invalidateAndCancel() }

        let appVersion = (Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String) ?? "dev"
        var request = URLRequest(url: url, timeoutInterval: timeoutSeconds)
        request.setValue("TsubasaX-macOS/\(appVersion)", forHTTPHeaderField: "User-Agent")
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await session.data(for: request)
        } catch let err as SubscriptionFetchError {
            throw err
        } catch {
            if let redirectErr = delegate.lastError {
                throw redirectErr
            }
            throw SubscriptionFetchError.transport(TsubasaXLogging.redactText(error.localizedDescription))
        }

        guard let http = response as? HTTPURLResponse else {
            throw SubscriptionFetchError.transport("非 HTTP 响应")
        }
        let userInfo = http.value(forHTTPHeaderField: SubscriptionUserInfo.headerName)
            .flatMap(SubscriptionUserInfo.parse)
        if http.statusCode == 304 {
            return .notModified(userInfo: userInfo)
        }
        guard (200...299).contains(http.statusCode) else {
            throw SubscriptionFetchError.httpError(http.statusCode)
        }
        guard data.count <= TsubasaURIParser.maxSubscriptionBytes else {
            throw SubscriptionFetchError.bodyTooLarge
        }

        let parsed: [ParsedTsubasaURI] = if let ssotRuntime {
            try CoreSSOTBridge.parseSubscription(data, runtime: ssotRuntime)
        } else {
            try TsubasaURIParser.parseSubscription(data)
        }
        let newETag = http.value(forHTTPHeaderField: "ETag")
        return .updated(nodes: parsed, etag: newETag, userInfo: userInfo)
    }
}

private final class StrictRedirectDelegate: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private let initialHTTPS: Bool
    private let lock = NSLock()
    private var redirectCount = 0
    private var capturedError: SubscriptionFetchError?

    init(initialHTTPS: Bool) {
        self.initialHTTPS = initialHTTPS
    }

    var lastError: SubscriptionFetchError? {
        lock.lock()
        defer { lock.unlock() }
        return capturedError
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection _: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let count = redirectCount
        lock.unlock()

        if count > 5 {
            setError(.tooManyRedirects)
            completionHandler(nil)
            return
        }
        let nextScheme = request.url?.scheme?.lowercased() ?? ""
        if nextScheme != "http", nextScheme != "https" {
            setError(.invalidURL(""))
            completionHandler(nil)
            return
        }
        if initialHTTPS, nextScheme != "https" {
            setError(.insecureRedirect)
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    private func setError(_ err: SubscriptionFetchError) {
        lock.lock()
        capturedError = err
        lock.unlock()
    }
}
