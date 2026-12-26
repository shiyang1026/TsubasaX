import Foundation

enum BoundedDownloadError: LocalizedError {
    case invalidResponse
    case httpStatus(Int)
    case exceedsLimit(UInt64)

    var errorDescription: String? {
        switch self {
        case .invalidResponse:
            return "远端未返回有效的 HTTP 响应"
        case let .httpStatus(code):
            return "远端请求返回 HTTP \(code)"
        case let .exceedsLimit(limit):
            return "远端响应体积超过 \(limit) 字节上限"
        }
    }
}

struct BoundedDownloadResult {
    let data: Data?
    let etag: String?
    let notModified: Bool
    let subscriptionUserInfoHeader: String?
}

enum BoundedHTTPDownloader {
    static func fetch(
        url: URL,
        etag: String?,
        timeout: TimeInterval,
        maxBytes: UInt64
    ) async throws -> BoundedDownloadResult {
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.setValue("tsubasax-ios", forHTTPHeaderField: "User-Agent")
        if let etag, !etag.isEmpty {
            request.setValue(etag, forHTTPHeaderField: "If-None-Match")
        }

        let delegate = ChunkedDownloadDelegate(
            initialScheme: url.scheme?.lowercased() ?? "https",
            maxBytes: maxBytes,
            previousETag: etag
        )
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeout
        config.timeoutIntervalForResource = max(timeout * 2, 30)
        let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                delegate.start(task: task, session: session, continuation: continuation)
            }
        } onCancel: {
            delegate.cancel()
        }
    }
}

private final class ChunkedDownloadDelegate: NSObject, @unchecked Sendable {
    private let initialScheme: String
    private let maxBytes: UInt64
    private let previousETag: String?
    private let maxRedirects = 5

    private let lock = NSLock()
    private var redirectCount = 0
    private var statusCode: Int?
    private var responseETag: String?
    private var responseUserInfo: String?
    private var buffer = Data()
    private var pendingError: (any Error)?
    private var continuation: CheckedContinuation<BoundedDownloadResult, any Error>?
    private var activeTask: URLSessionDataTask?
    private var activeSession: URLSession?
    private var finished = false

    init(initialScheme: String, maxBytes: UInt64, previousETag: String?) {
        self.initialScheme = initialScheme
        self.maxBytes = maxBytes
        self.previousETag = previousETag
    }

    func start(
        task: URLSessionDataTask,
        session: URLSession,
        continuation: CheckedContinuation<BoundedDownloadResult, any Error>
    ) {
        lock.lock()
        if finished {
            lock.unlock()
            session.invalidateAndCancel()
            continuation.resume(throwing: CancellationError())
            return
        }
        activeTask = task
        activeSession = session
        self.continuation = continuation
        lock.unlock()
        task.resume()
    }

    func cancel() {
        lock.lock()
        let task = activeTask
        let session = activeSession
        let cont = finishLocked()
        lock.unlock()
        task?.cancel()
        session?.invalidateAndCancel()
        cont?.resume(throwing: CancellationError())
    }

    private func failAndCancel(_ task: URLSessionDataTask, error: any Error) {
        lock.lock()
        if pendingError == nil {
            pendingError = error
        }
        lock.unlock()
        task.cancel()
    }

    private func finishLocked() -> CheckedContinuation<BoundedDownloadResult, any Error>? {
        guard !finished else { return nil }
        finished = true
        let cont = continuation
        continuation = nil
        activeTask = nil
        activeSession = nil
        return cont
    }
}

extension ChunkedDownloadDelegate: URLSessionDataDelegate {
    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping @Sendable (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let count = redirectCount
        lock.unlock()

        guard count <= maxRedirects,
              let nextScheme = request.url?.scheme?.lowercased(),
              nextScheme == "https" || nextScheme == "http"
        else {
            completionHandler(nil)
            return
        }
        if initialScheme == "https", nextScheme != "https" {
            completionHandler(nil)
            return
        }
        if response.statusCode == 301 || response.statusCode == 302
            || response.statusCode == 307 || response.statusCode == 308
        {
            completionHandler(request)
            return
        }
        completionHandler(nil)
    }

    func urlSession(
        _: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping @Sendable (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            failAndCancel(dataTask, error: BoundedDownloadError.invalidResponse)
            completionHandler(.cancel)
            return
        }
        if http.statusCode == 304 {
            lock.lock()
            statusCode = 304
            responseETag = previousETag
            responseUserInfo = http.value(forHTTPHeaderField: "Subscription-Userinfo")
            lock.unlock()
            completionHandler(.allow)
            return
        }
        guard http.statusCode == 200 else {
            failAndCancel(dataTask, error: BoundedDownloadError.httpStatus(http.statusCode))
            completionHandler(.cancel)
            return
        }
        if http.expectedContentLength > 0, UInt64(http.expectedContentLength) > maxBytes {
            failAndCancel(dataTask, error: BoundedDownloadError.exceedsLimit(maxBytes))
            completionHandler(.cancel)
            return
        }
        lock.lock()
        statusCode = http.statusCode
        responseETag = http.value(forHTTPHeaderField: "ETag")
        responseUserInfo = http.value(forHTTPHeaderField: "Subscription-Userinfo")
        if http.expectedContentLength > 0 {
            buffer.reserveCapacity(Int(min(UInt64(http.expectedContentLength), maxBytes)))
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if finished || pendingError != nil {
            lock.unlock()
            return
        }
        if UInt64(buffer.count) + UInt64(data.count) > maxBytes {
            pendingError = BoundedDownloadError.exceedsLimit(maxBytes)
            lock.unlock()
            dataTask.cancel()
            return
        }
        buffer.append(data)
        lock.unlock()
    }

    func urlSession(_ session: URLSession, task _: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let explicitErr = pendingError
        let code = statusCode
        let etag = responseETag
        let userInfoHeader = responseUserInfo
        let data = buffer
        let cont = finishLocked()
        lock.unlock()
        session.finishTasksAndInvalidate()

        guard let cont else { return }
        if let explicitErr {
            cont.resume(throwing: explicitErr)
        } else if let error {
            cont.resume(throwing: error)
        } else if code == 304 {
            cont.resume(
                returning: BoundedDownloadResult(
                    data: nil,
                    etag: etag,
                    notModified: true,
                    subscriptionUserInfoHeader: userInfoHeader
                )
            )
        } else if code == 200 {
            cont.resume(
                returning: BoundedDownloadResult(
                    data: data,
                    etag: etag,
                    notModified: false,
                    subscriptionUserInfoHeader: userInfoHeader
                )
            )
        } else {
            cont.resume(throwing: BoundedDownloadError.invalidResponse)
        }
    }
}
