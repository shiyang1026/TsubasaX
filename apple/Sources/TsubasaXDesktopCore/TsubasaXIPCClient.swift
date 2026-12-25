import Foundation
import Network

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

private struct SendBeforeDeliveryError: Error {
    let underlying: TsubasaXIPCClientError
}

// Persistent Unix Domain Socket IPC client built on Apple's event-driven Network.framework
// (`NWConnection` + `NWEndpoint.unix`) with a strict FIFO gate to prevent actor reentrancy races.
public actor TsubasaXIPCClient {
    public let socketPath: String
    private let clientName: String
    private let clientVersion: String
    private let ioTimeoutSeconds: Int
    private let networkQueue: DispatchQueue
    private var connection: NWConnection?
    private var nextRequestID: UInt64 = 1
    private var lastHandshake: HandshakeAck?
    private var isOperationInFlight = false
    private var waiters: [CheckedContinuation<Void, Never>] = []

    public init(
        socketPath: String,
        clientName: String = "tsubasax-macos",
        clientVersion: String = Bundle.main
            .object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "dev",
        ioTimeoutSeconds: Int = 35
    ) {
        self.socketPath = socketPath
        self.clientName = clientName
        self.clientVersion = clientVersion
        self.ioTimeoutSeconds = max(1, ioTimeoutSeconds)
        networkQueue = DispatchQueue(label: "io.github.shiyang1026.tsubasax.ipc.nw", qos: .userInitiated)
    }

    deinit {
        connection?.cancel()
    }

    public func isConnected() -> Bool {
        connection != nil
    }

    public func cachedHandshake() -> HandshakeAck? {
        lastHandshake
    }

    public func disconnect() {
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        lastHandshake = nil
    }

    @discardableResult
    public func connectAndHandshake() async throws -> HandshakeAck {
        await acquireGate()
        defer { releaseGate() }
        return try await connectAndHandshakeLocked()
    }

    public func getStatus() async throws -> HelperStatus {
        let response = try await send(.getStatus)
        guard case let .status(status) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("status")
        }
        return status
    }

    public func ping() async throws -> UInt64 {
        let response = try await send(.ping)
        guard case let .pong(serverTimeMS) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("pong")
        }
        return serverTimeMS
    }

    public func startCore(
        configPath: String,
        workingDir: String?,
        tempDir: String?,
        inboundMode: IPCInboundMode,
        outboundMode: IPCOutboundMode
    ) async throws -> CoreLifecycleAck {
        let response = try await send(
            .startCore(
                configPath: configPath,
                workingDir: workingDir,
                tempDir: tempDir,
                inboundMode: inboundMode,
                outboundMode: outboundMode
            )
        )
        guard case let .coreLifecycle(ack) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("core_lifecycle")
        }
        return ack
    }

    public func stopCore(
        gracefulTimeoutMS: UInt64 = TsubasaXIPCConstants.defaultGracefulStopMS
    ) async throws -> CoreLifecycleAck {
        let response = try await send(.stopCore(gracefulTimeoutMS: gracefulTimeoutMS))
        guard case let .coreLifecycle(ack) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("core_lifecycle")
        }
        return ack
    }

    public func restartCore(
        configPath: String,
        workingDir: String?,
        tempDir: String?,
        gracefulTimeoutMS: UInt64 = TsubasaXIPCConstants.defaultGracefulStopMS
    ) async throws -> CoreLifecycleAck {
        let response = try await send(
            .restartCore(
                configPath: configPath,
                workingDir: workingDir,
                tempDir: tempDir,
                gracefulTimeoutMS: gracefulTimeoutMS
            )
        )
        guard case let .coreLifecycle(ack) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("core_lifecycle")
        }
        return ack
    }

    public func reloadConfig(configPath: String) async throws -> CoreLifecycleAck {
        let response = try await send(.reloadConfig(configPath: configPath))
        guard case let .coreLifecycle(ack) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("core_lifecycle")
        }
        return ack
    }

    public func setInboundMode(_ mode: IPCInboundMode) async throws -> ModeState {
        let response = try await send(.setInboundMode(mode: mode))
        guard case let .modeState(state) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("mode_state")
        }
        return state
    }

    public func setOutboundMode(_ mode: IPCOutboundMode) async throws -> ModeState {
        let response = try await send(.setOutboundMode(mode: mode))
        guard case let .modeState(state) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("mode_state")
        }
        return state
    }

    public func recoverNetwork(force: Bool) async throws -> RecoveryReport {
        let response = try await send(.recoverNetwork(force: force))
        guard case let .recovery(report) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("recovery")
        }
        return report
    }

    public func getControlAPICredentials() async throws -> ControlAPICredentials {
        let response = try await send(.getControlAPICredentials)
        guard case let .controlAPICredentials(creds) = response else {
            throw TsubasaXIPCClientError.unexpectedResponse("control_api_credentials")
        }
        return creds
    }

    public func send(_ request: IPCRequest) async throws -> IPCResponse {
        await acquireGate()
        defer { releaseGate() }

        let hadExistingConnection = connection != nil
        if !hadExistingConnection {
            _ = try await connectAndHandshakeLocked()
        }
        do {
            return try await sendRawLocked(request)
        } catch is SendBeforeDeliveryError where hadExistingConnection {
            // Stale idle Unix socket failed before bytes were delivered (e.g. NWError 57);
            // reconnect and retry once safely for any request type.
            disconnect()
            _ = try await connectAndHandshakeLocked()
            do {
                return try await sendRawLocked(request)
            } catch let retryErr as SendBeforeDeliveryError {
                throw retryErr.underlying
            }
        } catch let sendErr as SendBeforeDeliveryError {
            throw sendErr.underlying
        } catch let err as TsubasaXIPCClientError where hadExistingConnection && request.isSafeToRetryOnDisconnect {
            switch err {
            case .connectionClosed, .ioFailed:
                disconnect()
                _ = try await connectAndHandshakeLocked()
                do {
                    return try await sendRawLocked(request)
                } catch let retryErr as SendBeforeDeliveryError {
                    throw retryErr.underlying
                }
            default:
                throw err
            }
        }
    }
}

extension TsubasaXIPCClient {
    private func acquireGate() async {
        if !isOperationInFlight {
            isOperationInFlight = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    private func releaseGate() {
        if !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.resume()
        } else {
            isOperationInFlight = false
        }
    }

    private func connectAndHandshakeLocked() async throws -> HandshakeAck {
        if connection != nil, let ack = lastHandshake {
            return ack
        }
        disconnect()
        let conn = try await openConnection()
        connection = conn
        do {
            let response = try await sendRawLocked(.handshake(clientName: clientName, clientVersion: clientVersion))
            guard case let .handshakeAck(ack) = response else {
                disconnect()
                throw TsubasaXIPCClientError.unexpectedResponse("handshake_ack")
            }
            lastHandshake = ack
            return ack
        } catch let sendErr as SendBeforeDeliveryError {
            disconnect()
            throw sendErr.underlying
        } catch {
            disconnect()
            throw error
        }
    }

    private func sendRawLocked(_ request: IPCRequest) async throws -> IPCResponse {
        guard let conn = connection else {
            throw TsubasaXIPCClientError.connectionClosed
        }
        let reqID = nextRequestID
        nextRequestID &+= 1
        if nextRequestID == 0 {
            nextRequestID = 1
        }
        let envelope = IPCRequestEnvelope(id: reqID, payload: request)
        let payload = try JSONEncoder().encode(envelope)
        let frame = try TsubasaXIPCFramer.encodeFrame(payload)

        do {
            let responsePayload = try await performTimedRoundTrip(connection: conn, frame: frame)
            let decoded = try JSONDecoder().decode(IPCResponseEnvelope.self, from: responsePayload)
            if decoded.id != 0, decoded.id != reqID {
                disconnect()
                throw TsubasaXIPCClientError.responseIDMismatch(expected: reqID, actual: decoded.id)
            }
            switch decoded.result {
            case let .ok(response):
                return response
            case let .err(protoErr):
                throw TsubasaXIPCClientError.protocolFailure(protoErr)
            }
        } catch let err as TsubasaXIPCClientError {
            if case .protocolFailure = err {
                throw err
            }
            disconnect()
            throw err
        } catch {
            disconnect()
            throw error
        }
    }

    private func openConnection() async throws -> NWConnection {
        let pathBytes = Array(socketPath.utf8)
        guard !pathBytes.isEmpty else {
            throw TsubasaXIPCClientError.invalidSocketPath("路径为空")
        }
        guard pathBytes.count <= TsubasaXIPCConstants.maxUnixSocketPathBytes else {
            throw TsubasaXIPCClientError.invalidSocketPath("路径超过 103 字节限制")
        }

        let conn = NWConnection(to: .unix(path: socketPath), using: .tcp)
        let queue = networkQueue
        let timeoutSec = ioTimeoutSeconds

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let gate = OnceContinuation(continuation)
                if Task.isCancelled {
                    conn.cancel()
                    gate.resume(throwing: CancellationError())
                    return
                }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .seconds(timeoutSec))
                timer.setEventHandler {
                    conn.stateUpdateHandler = nil
                    conn.cancel()
                    gate.resume(throwing: TsubasaXIPCClientError.timeout)
                }
                timer.resume()

                conn.stateUpdateHandler = { state in
                    switch state {
                    case .ready:
                        timer.cancel()
                        conn.stateUpdateHandler = nil
                        gate.resume(returning: conn)
                    case let .failed(err):
                        timer.cancel()
                        conn.stateUpdateHandler = nil
                        conn.cancel()
                        gate.resume(throwing: TsubasaXIPCClientError.connectionFailed(err.localizedDescription))
                    case .cancelled:
                        timer.cancel()
                        conn.stateUpdateHandler = nil
                        gate.resume(throwing: TsubasaXIPCClientError.connectionClosed)
                    case let .waiting(err):
                        timer.cancel()
                        conn.stateUpdateHandler = nil
                        conn.cancel()
                        gate.resume(throwing: TsubasaXIPCClientError.connectionFailed(err.localizedDescription))
                    default:
                        break
                    }
                }
                conn.start(queue: queue)
            }
        } onCancel: {
            queue.async {
                conn.cancel()
            }
        }
    }

    private func performTimedRoundTrip(connection conn: NWConnection, frame: Data) async throws -> Data {
        let queue = networkQueue
        let timeoutSec = ioTimeoutSeconds

        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                let gate = OnceContinuation(continuation)
                if Task.isCancelled {
                    conn.cancel()
                    gate.resume(throwing: CancellationError())
                    return
                }
                let timer = DispatchSource.makeTimerSource(queue: queue)
                timer.schedule(deadline: .now() + .seconds(timeoutSec))
                timer.setEventHandler {
                    conn.cancel()
                    gate.resume(throwing: TsubasaXIPCClientError.timeout)
                }
                timer.resume()

                conn.send(content: frame, completion: .contentProcessed { sendErr in
                    if let sendErr {
                        timer.cancel()
                        gate.resume(
                            throwing: SendBeforeDeliveryError(
                                underlying: .ioFailed(sendErr.localizedDescription)
                            )
                        )
                        return
                    }
                    Self.receiveExact(conn: conn, count: TsubasaXIPCConstants.frameHeaderLength) { headerResult in
                        switch headerResult {
                        case let .failure(err):
                            timer.cancel()
                            gate.resume(throwing: err)
                        case let .success(headerData):
                            do {
                                let bodyLen = try TsubasaXIPCFramer.decodeLengthHeader(headerData)
                                Self.receiveExact(conn: conn, count: bodyLen) { bodyResult in
                                    timer.cancel()
                                    switch bodyResult {
                                    case let .success(body):
                                        gate.resume(returning: body)
                                    case let .failure(err):
                                        gate.resume(throwing: err)
                                    }
                                }
                            } catch {
                                timer.cancel()
                                gate.resume(throwing: error)
                            }
                        }
                    }
                })
            }
        } onCancel: {
            queue.async {
                conn.cancel()
            }
        }
    }

    private static func receiveExact(
        conn: NWConnection,
        count: Int,
        accumulated: Data = Data(),
        completion: @escaping @Sendable (Result<Data, any Error>) -> Void
    ) {
        let remaining = count - accumulated.count
        if remaining <= 0 {
            completion(.success(accumulated))
            return
        }
        conn.receive(minimumIncompleteLength: remaining, maximumLength: remaining) { data, _, isComplete, error in
            if let error {
                completion(.failure(TsubasaXIPCClientError.ioFailed(error.localizedDescription)))
                return
            }
            var buffer = accumulated
            if let data, !data.isEmpty {
                buffer.append(data)
            }
            if buffer.count >= count {
                completion(.success(buffer))
            } else if isComplete {
                completion(.failure(TsubasaXIPCClientError.connectionClosed))
            } else {
                receiveExact(conn: conn, count: count, accumulated: buffer, completion: completion)
            }
        }
    }
}

private final class OnceContinuation<T: Sendable>: @unchecked Sendable {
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
