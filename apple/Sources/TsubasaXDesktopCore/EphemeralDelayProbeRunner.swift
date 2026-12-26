import Foundation
import TsubasaXCoreBridge
import TsubasaXShared

#if os(macOS)
import Darwin
#endif

public enum EphemeralDelayProbeError: LocalizedError, Sendable {
    case unsupportedPlatform
    case coreBinaryUnavailable
    case portAllocationFailed(Int32)
    case profileGenerationFailed(String)
    case coreSpawnFailed(String)
    case coreExitedEarly(code: Int32, stderr: String)
    case coreReadyTimeout
    case cancelled

    public var errorDescription: String? {
        switch self {
        case .unsupportedPlatform:
            return "当前平台不支持 CLI 离线测速"
        case .coreBinaryUnavailable:
            return "未找到内置 tsubasax-core，无法执行离线测速"
        case let .portAllocationFailed(code):
            return "分配临时测速端口失败（errno=\(code)）"
        case let .profileGenerationFailed(reason):
            return "生成离线测速配置失败：\(reason)"
        case let .coreSpawnFailed(reason):
            return "启动临时测速核心失败：\(reason)"
        case let .coreExitedEarly(code, stderr):
            let detail = stderr.isEmpty ? "" : "：\(stderr)"
            return "临时测速核心提前退出（exit=\(code)）\(detail)"
        case .coreReadyTimeout:
            return "临时测速核心启动超时"
        case .cancelled:
            return "离线测速已取消"
        }
    }
}

// Serializes ephemeral tsubasax-core processes via an explicit FIFO queue so Swift actor
// reentrancy at await points can never spawn overlapping cores or contend on temporary ports.
public actor EphemeralDelayProbeRunner {
    private struct ProbeExecutionContext {
        let configURL: URL
        let controlAddr: String
        let bearerToken: String
        let targetNodes: [String]
        let testURL: String
        let timeoutMS: Int
        let maxConcurrency: Int
    }

    private struct QueueWaiter {
        let id: UUID
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let coreExecutableURL: URL
    private let tempDirectory: URL
    private let ssotRuntime: any CoreRuntimeProvider
    private var isProbing = false
    private var waiters: [QueueWaiter] = []
    private var cancelledWaiterIDs: Set<UUID> = []

    public init(
        coreExecutableURL: URL,
        tempDirectory: URL,
        ssotRuntime: (any CoreRuntimeProvider)? = nil
    ) {
        self.coreExecutableURL = coreExecutableURL
        self.tempDirectory = tempDirectory
        self.ssotRuntime = ssotRuntime ?? CoreCLISSOTRuntime(executableURL: coreExecutableURL)
    }

    public func probeNodes(
        config: AppConfig,
        nodeSecrets: [UUID: NodeSecretCredentials],
        targetNodes: [String],
        testURL: String,
        timeoutMS: Int = 5000,
        maxConcurrency: Int = 6
    ) async throws -> [String: Int?] {
        #if os(macOS)
        let normalizedTargets = targetNodes
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !normalizedTargets.isEmpty else { return [:] }
        guard FileManager.default.isExecutableFile(atPath: coreExecutableURL.path) else {
            throw EphemeralDelayProbeError.coreBinaryUnavailable
        }
        try await acquireProbeSlot()
        defer { releaseProbeSlot() }
        try Task.checkCancellation()

        let port = try Self.allocateEphemeralLoopbackPort()
        let controlAddr = "127.0.0.1:\(port)"
        let bearerToken = UUID().uuidString.replacingOccurrences(of: "-", with: "").lowercased()
        let request = CoreSSOTDelayProbeRequest.from(
            config: config,
            nodeSecrets: nodeSecrets,
            options: CoreSSOTDelayProbeOptions(
                targetNodes: normalizedTargets,
                controlAddr: controlAddr,
                bearerToken: bearerToken,
                platform: "macos"
            )
        )
        let profileJSON = try await buildProfileOffActor(request: request)
        try Task.checkCancellation()

        let tempConfigURL = try writeTemporaryProbeConfig(profileJSON)
        defer { try? FileManager.default.removeItem(at: tempConfigURL) }

        return try await executeProbeProcess(
            ProbeExecutionContext(
                configURL: tempConfigURL,
                controlAddr: controlAddr,
                bearerToken: bearerToken,
                targetNodes: normalizedTargets,
                testURL: testURL,
                timeoutMS: timeoutMS,
                maxConcurrency: maxConcurrency
            )
        )
        #else
        _ = (config, nodeSecrets, targetNodes, testURL, timeoutMS, maxConcurrency)
        throw EphemeralDelayProbeError.unsupportedPlatform
        #endif
    }

    private func acquireProbeSlot() async throws {
        try Task.checkCancellation()
        if !isProbing {
            isProbing = true
            return
        }
        let waiterID = UUID()
        defer { cancelledWaiterIDs.remove(waiterID) }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                enqueueWaiter(id: waiterID, continuation: continuation)
            }
        } onCancel: {
            Task { await self.cancelWaiter(id: waiterID) }
        }
    }

    private func enqueueWaiter(id: UUID, continuation: CheckedContinuation<Void, any Error>) {
        if cancelledWaiterIDs.remove(id) != nil {
            continuation.resume(throwing: CancellationError())
            return
        }
        if !isProbing {
            isProbing = true
            continuation.resume()
            return
        }
        waiters.append(QueueWaiter(id: id, continuation: continuation))
    }

    private func cancelWaiter(id: UUID) {
        if let idx = waiters.firstIndex(where: { $0.id == id }) {
            let removed = waiters.remove(at: idx)
            removed.continuation.resume(throwing: CancellationError())
        } else {
            cancelledWaiterIDs.insert(id)
        }
    }

    private func releaseProbeSlot() {
        while !waiters.isEmpty {
            let next = waiters.removeFirst()
            next.continuation.resume()
            return
        }
        isProbing = false
    }

    #if os(macOS)
    private func buildProfileOffActor(request: CoreSSOTDelayProbeRequest) async throws -> String {
        let runtime = ssotRuntime
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let response = try CoreSSOTBridge.buildDelayProbeProfile(request: request, runtime: runtime)
                    continuation.resume(returning: response.configJSON)
                } catch {
                    continuation.resume(
                        throwing: EphemeralDelayProbeError.profileGenerationFailed(error.localizedDescription)
                    )
                }
            }
        }
    }

    private func writeTemporaryProbeConfig(_ json: String) throws -> URL {
        let fm = FileManager.default
        try fm.createDirectory(at: tempDirectory, withIntermediateDirectories: true)
        let fileURL = tempDirectory.appendingPathComponent("delay-probe-\(UUID().uuidString).json")
        // Create directly with 0600 permissions so node passwords and bearer tokens are never world-readable.
        let created = fm.createFile(
            atPath: fileURL.path,
            contents: Data(json.utf8),
            attributes: [.posixPermissions: NSNumber(value: 0o600)]
        )
        guard created else {
            throw EphemeralDelayProbeError.profileGenerationFailed("无法创建受保护的临时测速配置文件")
        }
        return fileURL
    }

    private func executeProbeProcess(_ context: ProbeExecutionContext) async throws -> [String: Int?] {
        let process = Process()
        process.executableURL = coreExecutableURL
        process.arguments = ["run", "-c", context.configURL.path]
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = FileHandle.nullDevice

        let stderrPipe = Pipe()
        process.standardError = stderrPipe
        let stderrBuffer = LockedBoundedStderr(limit: 4096)
        let stderrHandle = UncheckedPipeHandle(value: stderrPipe.fileHandleForReading)

        do {
            try process.run()
        } catch {
            throw EphemeralDelayProbeError.coreSpawnFailed(error.localizedDescription)
        }

        // Continuously drain stderr into a bounded buffer so a full OS pipe never blocks the core.
        DispatchQueue.global(qos: .utility).async {
            while true {
                let chunk = stderrHandle.value.availableData
                if chunk.isEmpty { break }
                stderrBuffer.append(chunk)
            }
        }

        let box = ProbeProcessBox(process: process)
        defer { box.terminateAndReap() }

        let client = try ControlAPIClient(
            credentials: ControlAPICredentials(addr: context.controlAddr, bearerToken: context.bearerToken)
        )

        return try await withTaskCancellationHandler {
            try await waitUntilReady(client: client, processBox: box, stderrBuffer: stderrBuffer)
            try Task.checkCancellation()
            return await client.testNodesConcurrently(
                nodeNames: context.targetNodes,
                testURL: context.testURL,
                timeoutMS: context.timeoutMS,
                maxConcurrency: context.maxConcurrency
            )
        } onCancel: {
            box.terminateNow()
        }
    }

    private func waitUntilReady(
        client: ControlAPIClient,
        processBox: ProbeProcessBox,
        stderrBuffer: LockedBoundedStderr
    ) async throws {
        let deadline = Date().addingTimeInterval(3.5)
        while Date() < deadline {
            try Task.checkCancellation()
            if let status = processBox.terminationStatusIfExited() {
                let detail = TsubasaXLogging.redactText(stderrBuffer.text())
                throw EphemeralDelayProbeError.coreExitedEarly(code: status, stderr: detail)
            }
            if await (try? client.fetchGroups()) != nil {
                return
            }
            try await Task.sleep(for: .milliseconds(80))
        }
        throw EphemeralDelayProbeError.coreReadyTimeout
    }

    static func allocateEphemeralLoopbackPort() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw EphemeralDelayProbeError.portAllocationFailed(errno)
        }
        defer { Darwin.close(fd) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: UInt32(INADDR_LOOPBACK).bigEndian)

        let bindResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.bind(fd, sockPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindResult == 0 else {
            throw EphemeralDelayProbeError.portAllocationFailed(errno)
        }

        var bound = sockaddr_in()
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameResult = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.getsockname(fd, sockPtr, &length)
            }
        }
        guard nameResult == 0 else {
            throw EphemeralDelayProbeError.portAllocationFailed(errno)
        }
        return UInt16(bigEndian: bound.sin_port)
    }
    #endif
}

#if os(macOS)
private struct UncheckedPipeHandle: @unchecked Sendable {
    let value: FileHandle
}

private final class LockedBoundedStderr: @unchecked Sendable {
    private let lock = NSLock()
    private let limit: Int
    private var storage = Data()

    init(limit: Int) {
        self.limit = limit
    }

    func append(_ chunk: Data) {
        lock.lock()
        defer { lock.unlock() }
        guard storage.count < limit else { return }
        let take = min(chunk.count, limit - storage.count)
        storage.append(chunk.prefix(take))
    }

    func text() -> String {
        lock.lock()
        let copy = storage
        lock.unlock()
        return String(data: copy, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
    }
}

private final class ProbeProcessBox: @unchecked Sendable {
    private let lock = NSLock()
    private let process: Process
    private var cleanedUp = false

    init(process: Process) {
        self.process = process
    }

    func terminationStatusIfExited() -> Int32? {
        lock.lock()
        defer { lock.unlock() }
        return process.isRunning ? nil : process.terminationStatus
    }

    func terminateNow() {
        lock.lock()
        let running = process.isRunning
        lock.unlock()
        if running {
            process.terminate()
        }
    }

    func terminateAndReap() {
        lock.lock()
        if cleanedUp {
            lock.unlock()
            return
        }
        cleanedUp = true
        let running = process.isRunning
        lock.unlock()

        if running {
            process.terminate()
            let deadline = Date().addingTimeInterval(1.0)
            while process.isRunning, Date() < deadline {
                Thread.sleep(forTimeInterval: 0.02)
            }
            if process.isRunning {
                let pid = process.processIdentifier
                if pid > 0 {
                    Darwin.kill(pid, SIGKILL)
                }
            }
            process.waitUntilExit()
        }
    }
}
#endif
