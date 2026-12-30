import Foundation
import NetworkExtension
import OSLog
import TsubasaXCoreBridge
import TsubasaXShared

#if canImport(Libtsubasax)
import Libtsubasax
#endif

final class PacketTunnelProvider: NEPacketTunnelProvider, @unchecked Sendable {
    private let controlQueue = DispatchQueue(
        label: "io.github.shiyang1026.tsubasax.tunnel-control",
        qos: .userInitiated
    )
    private let ipcQueue = DispatchQueue(
        label: "io.github.shiyang1026.tsubasax.tunnel-ipc",
        qos: .userInitiated,
        attributes: .concurrent
    )
    private let stateLock = NSLock()
    private let logger = TsubasaXLogging.logger(category: "PacketTunnel")
    private let logBuffer = TsubasaXLogRingBuffer(capacity: 512)
    private let containerPaths = TsubasaXContainerPaths.resolve()
    private lazy var stateCoordinator = TunnelStateCoordinator(paths: containerPaths)
    private lazy var rollingLogs = TsubasaXRollingLogStore(
        directory: containerPaths.extensionLogsDirectory,
        prefix: "tsubasax-extension"
    )

    private var serviceHandle: (any CoreServiceHandle)?
    private var memoryPressureSource: DispatchSourceMemoryPressure?
    private var memorySampleTimer: DispatchSourceTimer?
    private var lastWarningPressureAt = Date.distantPast
    private var lastCriticalPressureAt = Date.distantPast
    private var currentOutboundMode: OutboundMode = .rule
    private var currentSelectedDefault = ""

    #if canImport(Libtsubasax)
    private var platformAdapter: PlatformInterfaceAdapter?
    private let runtime = LiveLibtsubasaxRuntime()
    #endif

    override func startTunnel(
        options _: [String: NSObject]? = nil,
        completionHandler: @escaping @Sendable ((any Error)?) -> Void
    ) {
        controlQueue.async { [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            startTunnelOnControlQueue(completionHandler: completionHandler)
        }
    }

    override func stopTunnel(
        with reason: NEProviderStopReason,
        completionHandler: @escaping @Sendable () -> Void
    ) {
        controlQueue.async { [weak self] in
            guard let self else {
                completionHandler()
                return
            }
            stopTunnelOnControlQueue(reason: reason)
            completionHandler()
        }
    }

    override func sleep(completionHandler: @escaping @Sendable () -> Void) {
        controlQueue.async { [weak self] in
            guard let self else {
                completionHandler()
                return
            }
            // Pause periodic timers and quiesce idle tsubasa sessions so cellular radio enters RRC Idle.
            stopMemorySampler()
            currentServiceHandle()?.closeIdleConnections()
            #if canImport(Libtsubasax)
            runtime.freeOSMemory()
            #endif
            stateCoordinator.writeExtensionLogTail(logBuffer.snapshot(limit: 200))
            recordLog(level: "info", event: "tunnel_sleep", message: "设备休眠，已清理空闲会话并暂停采样")
            completionHandler()
        }
    }

    override func wake() {
        controlQueue.async { [weak self] in
            guard let self else { return }
            recordLog(level: "info", event: "tunnel_wake", message: "设备唤醒，正在复核底层网络路径")
            startMemorySampler()
            #if canImport(Libtsubasax)
            if let adapter = platformAdapter {
                adapter.refreshPathNow { [weak self] in
                    try? self?.currentServiceHandle()?.resetNetwork()
                }
            } else {
                try? currentServiceHandle()?.resetNetwork()
            }
            #else
            try? currentServiceHandle()?.resetNetwork()
            #endif
        }
    }

    override func handleAppMessage(
        _ messageData: Data,
        completionHandler: (@Sendable (Data?) -> Void)? = nil
    ) {
        guard let completionHandler else { return }
        // Dispatch IPC on a concurrent queue so slow URL tests never block stopTunnel/sleep/memory pressure.
        ipcQueue.async { [weak self] in
            guard let self else {
                completionHandler(nil)
                return
            }
            let handle = currentServiceHandle()
            let reply = AppMessageRouter.handle(
                requestData: messageData,
                service: handle,
                logBuffer: logBuffer,
                onModeChanged: { [weak self] newMode in
                    self?.updateOutboundMode(newMode)
                    self?.publishStatusSnapshot(state: .connected)
                },
                onSelectionChanged: { [weak self] group, outbound in
                    if group == TsubasaXConstants.groupDefault {
                        self?.updateSelectedDefault(outbound)
                        self?.publishStatusSnapshot(state: .connected)
                    }
                }
            )
            completionHandler(reply)
        }
    }
}

extension PacketTunnelProvider {
    private func currentServiceHandle() -> (any CoreServiceHandle)? {
        stateLock.lock()
        defer { stateLock.unlock() }
        return serviceHandle
    }

    private func setServiceHandle(_ handle: (any CoreServiceHandle)?) {
        stateLock.lock()
        serviceHandle = handle
        stateLock.unlock()
    }

    private func readOutboundMode() -> OutboundMode {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentOutboundMode
    }

    private func updateOutboundMode(_ mode: OutboundMode) {
        stateLock.lock()
        currentOutboundMode = mode
        stateLock.unlock()
    }

    private func readSelectedDefault() -> String {
        stateLock.lock()
        defer { stateLock.unlock() }
        return currentSelectedDefault
    }

    private func updateSelectedDefault(_ tag: String) {
        stateLock.lock()
        currentSelectedDefault = tag
        stateLock.unlock()
    }

    private func startTunnelOnControlQueue(completionHandler: @escaping @Sendable ((any Error)?) -> Void) {
        rollingLogs.pruneExpiredAndExcess()

        let decision = stateCoordinator.evaluateAndMarkExtensionStart()
        if decision.detectedPreviousCrash, let summary = decision.summary {
            recordLog(level: "warn", event: "previous_abnormal_exit", message: summary)
        }
        if decision.circuitTripped {
            let msg = decision.summary ?? "短时间内连续异常退出，已触发自动重连熔断"
            recordLog(level: "error", event: "crash_loop_circuit_tripped", message: msg)
            publishStatusSnapshot(state: .disconnected, lastError: msg)
            completionHandler(makeError(code: 1010, message: msg))
            return
        }

        do {
            let profileJSON = try String(contentsOf: containerPaths.sharedRuntimeProfileURL, encoding: .utf8)
            let metadata = try AtomicFileStore.readAndDecode(
                SharedRuntimeMetadata.self,
                from: containerPaths.sharedRuntimeMetaURL
            )
            updateOutboundMode(metadata.outboundMode)

            let cacheReset = ExtensionCacheMaintenance.resetOversizedCacheDBIfNeeded(paths: containerPaths)
            if cacheReset.didReset {
                recordLog(
                    level: "warn",
                    event: "cache_db_reset_oversized",
                    message: "隧道启动前已自动重置超限 cache.db 缓存",
                    context: [
                        "previous": ByteRateFormatter.formatBytes(cacheReset.previousBytes),
                        "previous_bytes": "\(cacheReset.previousBytes)",
                        "limit_bytes": "\(TsubasaXConstants.maxExtensionCacheDBBytes)",
                        "removed": cacheReset.removedFileNames.joined(separator: ","),
                    ]
                )
            }

            #if canImport(Libtsubasax)
            try startLibtsubasaxCore(profileJSON: profileJSON, metadata: metadata)
            #else
            throw CoreBridgeError.runtimeUnavailable
            #endif

            startMemoryPressureMonitor()
            startMemorySampler()
            let startStats = currentMemoryStats()
            recordMemorySample(startStats)
            publishStatusSnapshot(state: .connected, footprintBytes: startStats.processFootprint)
            recordLog(
                level: "info",
                event: "tunnel_started",
                message: "PacketTunnel 已就绪",
                context: memoryAndStorageContext(from: startStats)
            )
            completionHandler(nil)
        } catch {
            let desc = TsubasaXLogging.redactText(error.localizedDescription)
            recordLog(level: "error", event: "tunnel_start_failed", message: desc)
            stateCoordinator.recordStartupFailure(reason: desc, lastFootprintBytes: currentFootprint())
            publishStatusSnapshot(state: .disconnected, lastError: desc)
            stateCoordinator.writeExtensionLogTail(logBuffer.snapshot(limit: 200))
            completionHandler(error)
        }
    }

    #if canImport(Libtsubasax)
    private func startLibtsubasaxCore(profileJSON: String, metadata: SharedRuntimeMetadata) throws {
        try runtime.configure(
            paths: containerPaths,
            memoryLimitBytes: TsubasaXConstants.extensionMemoryHardLimitBytes,
            crashLogPath: containerPaths.sharedGoCrashLogURL.path
        )
        let adapter = PlatformInterfaceAdapter(provider: self, metadata: metadata, logBuffer: logBuffer)
        var err: NSError?
        guard let boxService = LibtsubasaxNewService(profileJSON, adapter, &err) else {
            throw err ?? CoreBridgeError.coreFailure("创建 libtsubasax 核心实例失败")
        }
        let handle = LiveLibtsubasaxServiceHandle(service: boxService)
        do {
            try handle.start()
        } catch {
            try? handle.close()
            adapter.stopPathMonitors()
            throw error
        }
        platformAdapter = adapter
        setServiceHandle(handle)
        // Immediately return transient .srs decoding and startup pages to XNU to settle below 30 MiB.
        runtime.freeOSMemory()
    }
    #endif

    private func stopTunnelOnControlQueue(reason: NEProviderStopReason) {
        stopMemorySampler()
        memoryPressureSource?.cancel()
        memoryPressureSource = nil

        #if canImport(Libtsubasax)
        platformAdapter?.stopPathMonitors()
        platformAdapter = nil
        #endif

        let handle = currentServiceHandle()
        setServiceHandle(nil)
        var stopContext = ["reason": "\(reason.rawValue)"]
        if let handle {
            if let snapshotData = try? handle.statusSnapshotJSON(),
               let snapshot = try? AtomicFileStore.makeDefaultDecoder().decode(
                   CoreStatusSnapshot.self,
                   from: snapshotData
               )
            {
                stopContext = snapshot.tunnelStopLogContext(stopReason: reason.rawValue)
            }
            try? handle.close()
        }
        #if canImport(Libtsubasax)
        runtime.clearCrashOutput()
        #endif

        let stopStats = currentMemoryStats()
        for (key, value) in memoryContext(from: stopStats) {
            stopContext[key] = value
        }
        stopContext["reason_label"] = TunnelProviderStopReason(rawValue: reason.rawValue)?.logLabel ?? "unknown"
        stateCoordinator.markExtensionCleanStop(
            stopReason: reason.rawValue,
            lastFootprintBytes: stopStats.processFootprint
        )
        publishStatusSnapshot(state: .disconnected, footprintBytes: stopStats.processFootprint)
        recordLog(
            level: "info",
            event: "tunnel_stopped",
            message: "PacketTunnel 已停止",
            context: stopContext
        )
        stateCoordinator.writeExtensionLogTail(logBuffer.snapshot(limit: 200))
    }

    private func startMemoryPressureMonitor() {
        memoryPressureSource?.cancel()
        let source = DispatchSource.makeMemoryPressureSource(
            eventMask: [.warning, .critical],
            queue: controlQueue
        )
        source.setEventHandler { [weak self] in
            guard let self, let event = memoryPressureSource?.data else { return }
            if event.contains(.critical) {
                triggerMemoryReclaim(level: .critical, origin: "dispatch_source_critical")
            } else if event.contains(.warning) {
                triggerMemoryReclaim(level: .warning, origin: "dispatch_source_warning")
            }
        }
        source.resume()
        memoryPressureSource = source
    }

    private func startMemorySampler() {
        stopMemorySampler()
        let timer = DispatchSource.makeTimerSource(queue: controlQueue)
        timer.schedule(deadline: .now() + 15, repeating: 15, leeway: .seconds(3))
        timer.setEventHandler { [weak self] in
            self?.sampleMemoryFootprint()
        }
        timer.resume()
        memorySampleTimer = timer
    }

    private func stopMemorySampler() {
        memorySampleTimer?.cancel()
        memorySampleTimer = nil
    }

    private func sampleMemoryFootprint() {
        let stats = currentMemoryStats()
        recordMemorySample(stats)
        if stats.processFootprint >= UInt64(TsubasaXConstants.extensionMemoryCriticalBytes) {
            triggerMemoryReclaim(level: .critical, origin: "footprint_threshold_critical")
        } else if stats.processFootprint >= UInt64(TsubasaXConstants.extensionMemoryWarningBytes) {
            triggerMemoryReclaim(level: .warning, origin: "footprint_threshold_warning")
        }
    }

    private func triggerMemoryReclaim(level: CoreMemoryPressureLevel, origin: String) {
        guard level == .critical || level == .warning else { return }
        let isCritical = level == .critical
        let now = Date()
        let elapsed = now.timeIntervalSince(isCritical ? lastCriticalPressureAt : lastWarningPressureAt)
        let cooldown = isCritical
            ? ExtensionMemoryReclaimGate.criticalCooldownSeconds
            : ExtensionMemoryReclaimGate.warningCooldownSeconds
        guard elapsed >= cooldown else { return }
        let beforeStats = currentMemoryStats()
        guard ExtensionMemoryReclaimGate.shouldReclaim(
            isCritical: isCritical,
            origin: origin,
            footprintBytes: beforeStats.processFootprint,
            elapsedSeconds: elapsed
        ) else { return }
        if isCritical { lastCriticalPressureAt = now } else { lastWarningPressureAt = now }

        recordMemorySample(beforeStats)
        currentServiceHandle()?.handleMemoryPressure(level)
        let afterStats = currentMemoryStats()
        recordMemorySample(afterStats)
        var context = memoryAndStorageContext(from: afterStats)
        context["origin"] = origin
        context["level"] = "\(level.rawValue)"
        context["before"] = ByteRateFormatter.formatBytes(beforeStats.processFootprint)
        context["after"] = ByteRateFormatter.formatBytes(afterStats.processFootprint)
        context["before_inuse"] = ByteRateFormatter.formatBytes(beforeStats.heapInuse)
        context["before_idle"] = ByteRateFormatter.formatBytes(beforeStats.heapIdle)
        context.removeValue(forKey: "footprint")
        recordLog(
            level: isCritical ? "error" : "warn",
            event: "memory_pressure_reclaim",
            message: "执行内存压力回收",
            context: context
        )
    }

    private func currentMemoryStats() -> MemoryStatsSnapshot {
        #if canImport(Libtsubasax)
        return runtime.readMemoryStats()
        #else
        return MemoryStatsSnapshot()
        #endif
    }

    private func memoryAndStorageContext(from stats: MemoryStatsSnapshot) -> [String: String] {
        var ctx = memoryContext(from: stats)
        let storage = ExtensionCacheMaintenance.storageFootprint(paths: containerPaths)
        ctx.merge(storage.logContext()) { _, new in new }
        return ctx
    }

    private func memoryContext(from stats: MemoryStatsSnapshot) -> [String: String] {
        [
            "footprint": ByteRateFormatter.formatBytes(stats.processFootprint),
            "heap_alloc": ByteRateFormatter.formatBytes(stats.heapAlloc),
            "heap_inuse": ByteRateFormatter.formatBytes(stats.heapInuse),
            "heap_idle": ByteRateFormatter.formatBytes(stats.heapIdle),
            "heap_rel": ByteRateFormatter.formatBytes(stats.heapReleased),
            "avail": ByteRateFormatter.formatBytes(stats.availableMemory),
            "goroutines": "\(stats.numGoroutine)",
        ]
    }

    private func currentFootprint() -> UInt64 {
        #if canImport(Libtsubasax)
        return runtime.readProcessFootprint()
        #else
        return 0
        #endif
    }

    private func publishStatusSnapshot(
        state: ConnectionLifecycleState,
        lastError: String? = nil,
        footprintBytes: UInt64? = nil
    ) {
        stateCoordinator.writeStatusSnapshot(
            TunnelSharedStatusSnapshot(
                state: state,
                outboundMode: readOutboundMode(),
                selectedDefault: readSelectedDefault(),
                processFootprintBytes: footprintBytes ?? currentFootprint(),
                lastError: lastError
            )
        )
    }

    private func recordLog(
        level: String,
        event: String,
        message: String,
        context: [String: String] = [:]
    ) {
        let entry = logBuffer.append(
            level: level,
            component: "packet-tunnel",
            event: event,
            message: message,
            context: context
        )
        rollingLogs.append(entry)
        // Reuse entry's already-redacted and length-bounded message/context so sensitive keys never leak to OSLog.
        let suffix: String
        if entry.context.isEmpty {
            suffix = ""
        } else {
            let pairs = entry.context.keys.sorted().map { key in
                "\(key)=\(entry.context[key] ?? "")"
            }
            suffix = " [" + pairs.joined(separator: " ") + "]"
        }
        let formatted = "\(entry.message)\(suffix)"
        switch level {
        case "error", "fatal":
            logger.error("\(event, privacy: .public): \(formatted, privacy: .public)")
        case "warn":
            logger.warning("\(event, privacy: .public): \(formatted, privacy: .public)")
        default:
            logger.info("\(event, privacy: .public): \(formatted, privacy: .public)")
        }
    }

    private func recordMemorySample(_ stats: MemoryStatsSnapshot) {
        stateCoordinator.updateRunningMemorySample(
            footprintBytes: stats.processFootprint,
            availableMemoryBytes: stats.availableMemory
        )
    }

    private func makeError(code: Int, message: String) -> NSError {
        NSError(
            domain: "io.github.shiyang1026.tsubasax.packet-tunnel",
            code: code,
            userInfo: [NSLocalizedDescriptionKey: message]
        )
    }
}
