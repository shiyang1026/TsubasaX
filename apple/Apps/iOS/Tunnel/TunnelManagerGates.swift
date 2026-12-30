import Foundation
@preconcurrency import NetworkExtension

final class IPCResponseGate: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Data?, any Error>?
    private var timer: DispatchSourceTimer?
    private var resolved = false

    func arm(continuation: CheckedContinuation<Data?, any Error>, timeoutSeconds: Double) {
        lock.lock()
        if resolved {
            lock.unlock()
            continuation.resume(throwing: CancellationError())
            return
        }
        self.continuation = continuation
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        let clamped = max(1.0, timeoutSeconds)
        source.schedule(deadline: .now() + clamped)
        source.setEventHandler { [weak self] in
            self?.resolve(.failure(TunnelManagerError.ipcFailed("扩展服务响应超时")))
        }
        timer = source
        lock.unlock()
        source.resume()
    }

    func resolve(_ result: Result<Data?, any Error>) {
        lock.lock()
        guard !resolved else {
            lock.unlock()
            return
        }
        resolved = true
        let cont = continuation
        let activeTimer = timer
        continuation = nil
        timer = nil
        lock.unlock()
        activeTimer?.cancel()
        cont?.resume(with: result)
    }
}

final class TunnelStatusWaitGate: @unchecked Sendable {
    private let lock = NSLock()
    private var sawConnecting: Bool
    private var continuation: CheckedContinuation<TunnelConnectWaitResult, Never>?
    private var timer: DispatchSourceTimer?
    private var resolvedValue: TunnelConnectWaitResult?

    init(initialConnecting: Bool) {
        sawConnecting = initialConnecting
    }

    func arm(continuation: CheckedContinuation<TunnelConnectWaitResult, Never>, timeoutSeconds: Double) {
        lock.lock()
        if let already = resolvedValue {
            lock.unlock()
            continuation.resume(returning: already)
            return
        }
        self.continuation = continuation
        let source = DispatchSource.makeTimerSource(queue: DispatchQueue.global(qos: .utility))
        source.schedule(deadline: .now() + max(0.2, timeoutSeconds))
        source.setEventHandler { [weak self] in
            self?.resolve(.timedOut)
        }
        timer = source
        lock.unlock()
        source.resume()
    }

    @discardableResult
    func observeStatus(_ status: NEVPNStatus) -> Bool {
        let outcome: TunnelConnectWaitResult?
        lock.lock()
        if resolvedValue != nil {
            lock.unlock()
            return true
        }
        switch status {
        case .connected:
            outcome = .connected
        case .connecting, .reasserting:
            sawConnecting = true
            outcome = nil
        case .disconnected, .invalid:
            outcome = sawConnecting ? .failed : nil
        case .disconnecting:
            outcome = nil
        @unknown default:
            outcome = nil
        }
        guard let outcome else {
            lock.unlock()
            return false
        }
        resolvedValue = outcome
        let cont = continuation
        let activeTimer = timer
        continuation = nil
        timer = nil
        lock.unlock()
        activeTimer?.cancel()
        cont?.resume(returning: outcome)
        return true
    }

    func resolve(_ value: TunnelConnectWaitResult) {
        lock.lock()
        guard resolvedValue == nil else {
            lock.unlock()
            return
        }
        resolvedValue = value
        let cont = continuation
        let activeTimer = timer
        continuation = nil
        timer = nil
        lock.unlock()
        activeTimer?.cancel()
        cont?.resume(returning: value)
    }
}
