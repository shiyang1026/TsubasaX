import Darwin
import Foundation
import Network
import NetworkExtension
import OSLog
import TsubasaXShared

#if canImport(Libtsubasax)
import Libtsubasax

private final class SendableErrorBox: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Error?

    func store(_ error: Error?) {
        lock.lock()
        stored = error
        lock.unlock()
    }

    func load() -> Error? {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}

final class PlatformInterfaceAdapter: NSObject, LibtsubasaxPlatformInterfaceProtocol, @unchecked Sendable {
    private weak var provider: NEPacketTunnelProvider?
    private let metadata: SharedRuntimeMetadata
    private let logBuffer: TsubasaXLogRingBuffer
    private let logger = TsubasaXLogging.logger(category: "PlatformInterface")
    private let monitorQueue = DispatchQueue(label: "io.github.shiyang1026.tsubasax.path-monitor", qos: .utility)

    private let stateLock = NSLock()
    private let listenerLock = NSLock()
    private var nwMonitor: NWPathMonitor?
    private var activeListener: (any LibtsubasaxInterfaceUpdateListenerProtocol)?
    private var debounceWorkItem: DispatchWorkItem?
    private var debounceGeneration: UInt64 = 0
    private var planner = NetworkPathTransitionPlanner(debounceMilliseconds: 400)
    private var currentExpensiveInterfaceName: String?
    private var startupCompleted = true
    private var latestStartupResolved: ResolvedDefaultInterface?
    private var startupSemaphore: DispatchSemaphore?

    init(
        provider: NEPacketTunnelProvider,
        metadata: SharedRuntimeMetadata,
        logBuffer: TsubasaXLogRingBuffer
    ) {
        self.provider = provider
        self.metadata = metadata
        self.logBuffer = logBuffer
    }

    func usePlatformAutoDetectControl() -> Bool {
        false
    }

    func autoDetectControl(_: Int32) throws {}

    func underNetworkExtension() -> Bool {
        true
    }

    func includeAllNetworks() -> Bool {
        metadata.includeAllNetworks
    }

    func clearDNSCache() {
        // Re-applying tunnel settings is handled by provider.reasserting only when needed.
    }

    func writeLog(_ level: Int32, message: String?) {
        let text = (message ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return }
        let levelName = mapCoreLogLevel(level)
        logBuffer.append(
            level: levelName,
            component: "tsubasax-core",
            event: "core_log",
            message: text
        )
        let redacted = TsubasaXLogging.redactText(text)
        switch level {
        case ...2:
            logger.error("\(redacted, privacy: .public)")
        case 3:
            logger.warning("\(redacted, privacy: .public)")
        case 4:
            logger.info("\(redacted, privacy: .public)")
        default:
            logger.debug("\(redacted, privacy: .public)")
        }
    }

    func getInterfaces() throws -> any LibtsubasaxNetworkInterfaceIteratorProtocol {
        stateLock.lock()
        let expensiveName = currentExpensiveInterfaceName
        stateLock.unlock()
        return NetworkInterfaceListIterator(
            SystemInterfaceEnumerator.enumerate(expensiveInterfaceName: expensiveName)
        )
    }

    func openTun(_ options: (any LibtsubasaxTunOptionsProtocol)?, ret0_ ret0: UnsafeMutablePointer<Int32>?) throws {
        guard let provider else {
            throw makeAdapterError(code: 2001, message: "PacketTunnelProvider 不可用")
        }
        guard let options else {
            throw makeAdapterError(code: 2002, message: "TUN 配置参数为空")
        }

        let settings = try TunnelNetworkSettingsBuilder.build(options: options, metadata: metadata)
        let semaphore = DispatchSemaphore(value: 0)
        let errorBox = SendableErrorBox()

        provider.setTunnelNetworkSettings(settings) { error in
            errorBox.store(error)
            semaphore.signal()
        }

        let waitResult = semaphore.wait(timeout: .now() + 10)
        if waitResult == .timedOut {
            throw makeAdapterError(code: 2003, message: "应用系统网络配置超时")
        }
        if let applyError = errorBox.load() {
            throw applyError
        }

        var tunFD = LibtsubasaxGetTunnelFileDescriptor()
        // Fallback to KVC only when the utun FD sits beyond the standard scan ceiling.
        if tunFD < 0,
           let kvcFD = provider.packetFlow.value(forKeyPath: "socket.fileDescriptor") as? Int32,
           kvcFD >= 0
        {
            tunFD = kvcFD
        }
        guard tunFD >= 0 else {
            throw makeAdapterError(code: 2004, message: "无法获取 utun 文件描述符")
        }

        ret0?.pointee = tunFD
        logBuffer.append(
            level: "info",
            component: "packet-tunnel",
            event: "tun_opened",
            message: "已打开 utun 虚拟网卡",
            context: [
                "fd": "\(tunFD)",
                "mtu": "\(settings.mtu?.intValue ?? 0)",
                "ipv6": "\(metadata.enableIPv6)",
            ]
        )
    }

    func startDefaultInterfaceMonitor(_ listener: (any LibtsubasaxInterfaceUpdateListenerProtocol)?) throws {
        guard let listener else { return }

        // Exclude .other interfaces so the tunnel's own utun interface does not shadow physical path changes.
        let monitor = NWPathMonitor(prohibitedInterfaceTypes: [.other])
        let semaphore = DispatchSemaphore(value: 0)

        stateLock.lock()
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        debounceGeneration &+= 1
        nwMonitor?.cancel()
        let previousSemaphore = startupSemaphore
        nwMonitor = monitor
        activeListener = listener
        planner.reset()
        currentExpensiveInterfaceName = nil
        startupCompleted = false
        latestStartupResolved = nil
        startupSemaphore = semaphore
        stateLock.unlock()
        previousSemaphore?.signal()

        monitor.pathUpdateHandler = { [weak self] path in
            self?.handleMonitorPathUpdate(path, monitor: monitor)
        }
        monitor.start(queue: monitorQueue)

        // Synchronously await an initial usable physical interface before sing-box enters StartStatePostStart,
        // absorbing transient Wi-Fi -> Cellular handoffs without stalling Airplane Mode indefinitely.
        _ = semaphore.wait(timeout: .now() + .milliseconds(1200))
        commitStartupInterface(for: monitor)
    }

    func closeDefaultInterfaceMonitor(_: (any LibtsubasaxInterfaceUpdateListenerProtocol)?) throws {
        stopPathMonitors()
    }
}

extension PlatformInterfaceAdapter {
    func stopPathMonitors() {
        stateLock.lock()
        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        debounceGeneration &+= 1
        nwMonitor?.cancel()
        nwMonitor = nil
        activeListener = nil
        planner.reset()
        currentExpensiveInterfaceName = nil
        startupCompleted = true
        latestStartupResolved = nil
        let pendingSemaphore = startupSemaphore
        startupSemaphore = nil
        stateLock.unlock()
        pendingSemaphore?.signal()

        // Drain any in-flight listener.updateDefaultInterface callback before returning to stopTunnel/close.
        listenerLock.lock()
        listenerLock.unlock()
    }

    func refreshPathNow(onUnchanged: (@Sendable () -> Void)? = nil) {
        monitorQueue.async { [weak self] in
            guard let self else { return }
            stateLock.lock()
            guard startupCompleted, let monitor = nwMonitor else {
                stateLock.unlock()
                onUnchanged?()
                return
            }
            debounceWorkItem?.cancel()
            debounceWorkItem = nil
            debounceGeneration &+= 1
            stateLock.unlock()

            let changed = dispatchResolved(resolvePath(monitor.currentPath), monitor: monitor)
            if !changed {
                onUnchanged?()
            }
        }
    }

    private func handleMonitorPathUpdate(_ path: NWPath, monitor: NWPathMonitor) {
        let resolved = resolvePath(path)

        stateLock.lock()
        guard nwMonitor === monitor, activeListener != nil else {
            stateLock.unlock()
            return
        }
        if !startupCompleted {
            latestStartupResolved = resolved
            if resolved.isAvailable {
                let pendingSemaphore = startupSemaphore
                startupSemaphore = nil
                stateLock.unlock()
                pendingSemaphore?.signal()
            } else {
                stateLock.unlock()
            }
            return
        }

        debounceWorkItem?.cancel()
        debounceWorkItem = nil
        debounceGeneration &+= 1
        let mode = planner.planDispatch(for: resolved)
        switch mode {
        case .ignore:
            stateLock.unlock()
        case .immediate:
            stateLock.unlock()
            dispatchResolved(resolved, monitor: monitor)
        case let .debounced(milliseconds):
            let generation = debounceGeneration
            let item = DispatchWorkItem { [weak self] in
                self?.handleDebouncedPath(monitor: monitor, generation: generation)
            }
            debounceWorkItem = item
            stateLock.unlock()
            monitorQueue.asyncAfter(deadline: .now() + .milliseconds(milliseconds), execute: item)
        }
    }

    private func handleDebouncedPath(monitor: NWPathMonitor, generation: UInt64) {
        stateLock.lock()
        guard nwMonitor === monitor, startupCompleted, debounceGeneration == generation else {
            stateLock.unlock()
            return
        }
        debounceWorkItem = nil
        stateLock.unlock()

        // Re-read monitor.currentPath instead of replaying a 400 ms old snapshot.
        let fresh = resolvePath(monitor.currentPath)
        dispatchResolved(fresh, monitor: monitor)
    }

    private func commitStartupInterface(for monitor: NWPathMonitor) {
        listenerLock.lock()
        defer { listenerLock.unlock() }

        stateLock.lock()
        guard nwMonitor === monitor, activeListener != nil else {
            stateLock.unlock()
            return
        }
        let cached = latestStartupResolved
        stateLock.unlock()

        // Evaluate monitor.currentPath outside stateLock so timeout fallback picks up a freshly satisfied link.
        let sampled: ResolvedDefaultInterface? = if let cached, cached.isAvailable {
            nil
        } else {
            resolvePath(monitor.currentPath)
        }

        stateLock.lock()
        guard nwMonitor === monitor, let listener = activeListener else {
            stateLock.unlock()
            return
        }
        startupCompleted = true
        startupSemaphore = nil
        let initial: ResolvedDefaultInterface = if let latest = latestStartupResolved, latest.isAvailable {
            latest
        } else if let sampled, sampled.isAvailable {
            sampled
        } else {
            latestStartupResolved ?? sampled ?? .none
        }
        let changed = planner.commit(initial)
        currentExpensiveInterfaceName = initial.isExpensive ? initial.interfaceName : nil
        stateLock.unlock()

        if changed {
            notifyInterfaceChanged(initial, listener: listener)
        }
    }

    @discardableResult
    private func dispatchResolved(_ resolved: ResolvedDefaultInterface, monitor: NWPathMonitor) -> Bool {
        listenerLock.lock()
        defer { listenerLock.unlock() }

        stateLock.lock()
        guard nwMonitor === monitor, startupCompleted, let listener = activeListener else {
            stateLock.unlock()
            return false
        }
        let changed = planner.commit(resolved)
        currentExpensiveInterfaceName = resolved.isExpensive ? resolved.interfaceName : nil
        stateLock.unlock()

        guard changed else { return false }
        notifyInterfaceChanged(resolved, listener: listener)
        return true
    }

    private func notifyInterfaceChanged(
        _ resolved: ResolvedDefaultInterface,
        listener: any LibtsubasaxInterfaceUpdateListenerProtocol
    ) {
        logBuffer.append(
            level: "info",
            component: "packet-tunnel",
            event: "default_interface_changed",
            message: "底层网络路径已变更",
            context: [
                "interface": resolved.interfaceName.isEmpty ? "none" : resolved.interfaceName,
                "index": "\(resolved.interfaceIndex)",
                "expensive": "\(resolved.isExpensive)",
                "constrained": "\(resolved.isConstrained)",
            ]
        )
        listener.updateDefaultInterface(
            resolved.interfaceName,
            interfaceIndex: resolved.interfaceIndex,
            isExpensive: resolved.isExpensive,
            isConstrained: resolved.isConstrained
        )
    }

    private func resolvePath(_ path: NWPath) -> ResolvedDefaultInterface {
        let availability: NetworkPathAvailability = switch path.status {
        case .satisfied:
            .satisfied
        case .requiresConnection:
            .requiresConnection
        case .unsatisfied:
            .unsatisfied
        @unknown default:
            .unsatisfied
        }
        let candidates = path.availableInterfaces.map { iface in
            NetworkInterfaceCandidate(
                name: iface.name,
                index: Int32(clamping: iface.index),
                isPhysical: iface.type != .loopback && iface.type != .other
            )
        }
        let snapshot = NetworkPathSnapshot(
            availability: availability,
            interfaces: candidates,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained
        )
        return NetworkPathTransitionPlanner.resolve(snapshot) { name in
            let idx = if_nametoindex(name)
            return idx == 0 ? -1 : Int32(clamping: idx)
        }
    }

    private func mapCoreLogLevel(_ level: Int32) -> String {
        switch level {
        case ...1:
            return "fatal"
        case 2:
            return "error"
        case 3:
            return "warn"
        case 4:
            return "info"
        default:
            return "debug"
        }
    }

    private func makeAdapterError(code: Int, message: String) -> NSError {
        NSError(
            domain: "io.github.shiyang1026.tsubasax.packet-tunnel",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
#endif
