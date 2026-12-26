import Foundation

public enum TsubasaXIPCClientError: LocalizedError, Sendable {
    case invalidSocketPath(String)
    case connectionFailed(String)
    case ioFailed(String)
    case timeout
    case connectionClosed
    case protocolFailure(IPCProtocolError)
    case unexpectedResponse(String)
    case responseIDMismatch(expected: UInt64, actual: UInt64)

    public var errorDescription: String? {
        switch self {
        case let .invalidSocketPath(reason):
            return "IPC 套接字路径无效：\(reason)"
        case let .connectionFailed(reason):
            return "无法连接到 tsubasax-helper 服务：\(reason)"
        case let .ioFailed(reason):
            return "IPC 通信失败：\(reason)"
        case .timeout:
            return "与 tsubasax-helper 通信超时"
        case .connectionClosed:
            return "tsubasax-helper 连接已断开"
        case let .protocolFailure(err):
            return err.message
        case let .unexpectedResponse(expected):
            return "tsubasax-helper 返回了非预期响应（期望 \(expected)）"
        case let .responseIDMismatch(expected, actual):
            return "IPC 响应序号不匹配（期望 \(expected)，收到 \(actual)）"
        }
    }

    public var isAdminPrivilegeRequired: Bool {
        switch self {
        case let .protocolFailure(err):
            return err.isAdminPrivilegeRequired
        default:
            return false
        }
    }

    public var isCoreAlreadyStopped: Bool {
        switch self {
        case let .protocolFailure(err):
            return err.code == .invalidState && err.message.localizedCaseInsensitiveContains("already stopped")
        default:
            return false
        }
    }

    public var isCoreAlreadyRunning: Bool {
        switch self {
        case let .protocolFailure(err):
            return err.code == .invalidState && err.message.localizedCaseInsensitiveContains("already running")
        default:
            return false
        }
    }
}

struct SendBeforeDeliveryError: Error {
    let underlying: TsubasaXIPCClientError
}

final class OnceContinuation<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, any Error>?

    init(_ continuation: CheckedContinuation<T, any Error>) {
        self.continuation = continuation
    }

    func resume(returning value: T) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(returning: value)
    }

    func resume(throwing error: any Error) {
        lock.lock()
        let cont = continuation
        continuation = nil
        lock.unlock()
        cont?.resume(throwing: error)
    }
}
