import Foundation

struct BoundedProbeResponse {
    let response: HTTPURLResponse
    let data: Data
    let ttfbMS: Int?
}

// Drives bounded HTTP data reads with redirect/downgrade enforcement and waits for
// didFinishCollecting before resolving so every probe captures pure HTTP TTFB.
final class ServiceProbeTaskDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let maxRedirects: Int
    private let bodyLimit: Int
    private let lock = NSLock()
    private var redirectCount = 0
    private var httpResponse: HTTPURLResponse?
    private var buffer = Data()
    private var reachedLimit = false
    private var ttfbMS: Int?
    private var continuation: CheckedContinuation<BoundedProbeResponse, any Error>?
    private var pendingResult: Result<BoundedProbeResponse, any Error>?

    init(maxRedirects: Int, bodyLimit: Int) {
        self.maxRedirects = maxRedirects
        self.bodyLimit = max(0, bodyLimit)
    }

    func arm(continuation: CheckedContinuation<BoundedProbeResponse, any Error>) {
        lock.lock()
        if let result = pendingResult {
            pendingResult = nil
            lock.unlock()
            continuation.resume(with: result)
            return
        }
        self.continuation = continuation
        lock.unlock()
    }

    func urlSession(
        _: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        lock.lock()
        redirectCount += 1
        let count = redirectCount
        lock.unlock()

        let prevScheme = response.url?.scheme?.lowercased() ?? ""
        let nextScheme = request.url?.scheme?.lowercased() ?? ""
        if count > maxRedirects || (prevScheme == "https" && nextScheme != "https") {
            task.cancel()
            completionHandler(nil)
            return
        }
        completionHandler(request)
    }

    func urlSession(
        _: URLSession,
        dataTask _: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        guard let http = response as? HTTPURLResponse else {
            completionHandler(.cancel)
            return
        }
        lock.lock()
        httpResponse = http
        if bodyLimit == 0 {
            reachedLimit = true
            lock.unlock()
            completionHandler(.cancel)
            return
        }
        lock.unlock()
        completionHandler(.allow)
    }

    func urlSession(_: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        lock.lock()
        if reachedLimit || bodyLimit == 0 {
            lock.unlock()
            dataTask.cancel()
            return
        }
        let remaining = bodyLimit - buffer.count
        if remaining > 0 {
            buffer.append(data.prefix(remaining))
        }
        let done = buffer.count >= bodyLimit
        if done {
            reachedLimit = true
        }
        lock.unlock()
        if done {
            dataTask.cancel()
        }
    }

    func urlSession(
        _: URLSession,
        task _: URLSessionTask,
        didFinishCollecting metrics: URLSessionTaskMetrics
    ) {
        guard let tx = metrics.transactionMetrics.last(where: {
                  $0.requestStartDate != nil && $0.responseStartDate != nil
              }),
              let reqStart = tx.requestStartDate,
              let respStart = tx.responseStartDate
        else {
            return
        }
        let elapsed = respStart.timeIntervalSince(reqStart)
        guard elapsed >= 0 else { return }
        let ms = max(1, Int((elapsed * 1000).rounded()))
        lock.lock()
        ttfbMS = ms
        lock.unlock()
    }

    func urlSession(_: URLSession, task _: URLSessionTask, didCompleteWithError error: (any Error)?) {
        lock.lock()
        let result: Result<BoundedProbeResponse, any Error>
        let isLimitCancel = reachedLimit && (error as? URLError)?.code == .cancelled
        if let http = httpResponse, error == nil || isLimitCancel {
            result = .success(BoundedProbeResponse(response: http, data: buffer, ttfbMS: ttfbMS))
        } else {
            result = .failure(error ?? URLError(.badServerResponse))
        }
        let cont = continuation
        continuation = nil
        if cont == nil {
            pendingResult = result
        }
        lock.unlock()
        cont?.resume(with: result)
    }
}
