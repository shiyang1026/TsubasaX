package io.github.shiyang1026.tsubasax.vpn

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.net.ConnectivityManager
import android.net.Network
import android.net.VpnService
import android.os.IBinder
import android.os.ParcelFileDescriptor
import android.os.PowerManager
import android.os.Process
import android.os.SystemClock
import androidx.core.content.ContextCompat
import io.github.shiyang1026.tsubasax.logging.RollingFileLogStore
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogRingBuffer
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeException
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeProvider
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreMemoryPressure
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreRuntimeBridge
import io.github.shiyang1026.tsubasax.vpn.bridge.ManagedCoreService
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.delay
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.SerializationException
import timber.log.Timber
import java.io.IOException
import java.util.concurrent.atomic.AtomicBoolean

class TsubasaVpnService : VpnService() {
    private val serviceScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)
    private val lifecycleMutex = Mutex()
    private val stateMachine = VpnStateMachine()
    private val broadcaster = VpnCallbackBroadcaster()
    private val memoryWatermarkPolicy = VpnMemoryWatermarkPolicy()
    private val isScreenInteractive = AtomicBoolean(true)
    private val logLock = Any()

    private lateinit var runtimeConfigStore: RuntimeConfigStore
    private lateinit var notificationController: VpnNotificationController
    private lateinit var networkMonitor: DefaultNetworkMonitor
    private lateinit var platformBridge: VpnPlatformBridge
    private lateinit var vpnLogStore: RollingFileLogStore

    @Volatile
    private var vpnLogRingBuffer: TsubasaXLogRingBuffer =
        TsubasaXLogRingBuffer(TsubasaConstants.LOG_RING_BUFFER_CAPACITY)

    private val coreBridge: CoreRuntimeBridge
        get() = CoreBridgeProvider.runtimeBridge()

    @Volatile
    private var activeService: ManagedCoreService? = null

    @Volatile
    private var tunDescriptor: ParcelFileDescriptor? = null

    private var telemetryJob: Job? = null
    private var postStartReclaimJob: Job? = null
    private var screenReceiverRegistered = false

    private val screenReceiver =
        object : BroadcastReceiver() {
            override fun onReceive(
                context: Context?,
                intent: Intent?,
            ) {
                when (intent?.action) {
                    Intent.ACTION_SCREEN_ON -> isScreenInteractive.set(true)
                    Intent.ACTION_SCREEN_OFF -> isScreenInteractive.set(false)
                }
            }
        }

    private val binder =
        TsubasaVpnBinder(
            object : VpnBinderHost {
                override val broadcaster: VpnCallbackBroadcaster
                    get() = this@TsubasaVpnService.broadcaster

                override fun currentSnapshot(): VpnServiceSnapshot = stateMachine.snapshot()

                override fun activeCoreService(): ManagedCoreService? = activeService

                override fun startTunnelFromFileAsync(
                    configFilePath: String?,
                    activeNodeName: String?,
                    outboundMode: String?,
                    allowLan: Boolean,
                ) {
                    val loaded =
                        runtimeConfigStore.readLaunchConfig(configFilePath)
                            ?: throw IllegalArgumentException("Runtime config file not found or invalid")
                    val node = activeNodeName?.ifBlank { null } ?: loaded.activeNodeName
                    val mode = outboundMode?.ifBlank { null } ?: loaded.outboundMode
                    serviceScope.launch { startTunnelInternal(loaded.configJson, node, mode, allowLan) }
                }

                override fun startTunnelAsync(
                    configJson: String,
                    activeNodeName: String,
                    outboundMode: String,
                    allowLan: Boolean,
                ) {
                    serviceScope.launch { startTunnelInternal(configJson, activeNodeName, outboundMode, allowLan) }
                }

                override fun stopTunnelAsync() {
                    serviceScope.launch { stopTunnelInternal(revoked = false) }
                }

                override fun onOutboundModeChanged(mode: String) {
                    publishState(stateMachine.updateOutboundMode(mode))
                }

                override fun onActiveNodeChanged(nodeName: String) {
                    publishState(stateMachine.updateActiveNode(nodeName))
                }

                override fun readProcessFootprint(): Long = coreBridge.readProcessFootprint()

                override fun getRecentLogsJson(limit: Int): String =
                    VpnLogCodec.encode(vpnLogRingBuffer.snapshot(), limit)

                override fun clearLogs() {
                    resetVpnLogBuffer()
                }
            },
        )

    override fun onCreate() {
        super.onCreate()
        vpnLogStore = RollingFileLogStore(VpnStoragePaths.vpnLogDir(applicationContext))
        resetVpnLogBuffer()

        runtimeConfigStore = RuntimeConfigStore.forContext(applicationContext)
        val powerManager = getSystemService(Context.POWER_SERVICE) as? PowerManager
        isScreenInteractive.set(powerManager?.isInteractive != false)
        notificationController =
            VpnNotificationController(
                context = applicationContext,
                throttlePolicy =
                    NotificationThrottlePolicy(
                        minStatsIntervalMs = TsubasaConstants.NOTIFICATION_THROTTLE_MS,
                        elapsedRealtimeMs = SystemClock::elapsedRealtime,
                        isScreenInteractive = { isScreenInteractive.get() },
                    ),
            )
        val connectivityManager = getSystemService(Context.CONNECTIVITY_SERVICE) as ConnectivityManager
        networkMonitor =
            DefaultNetworkMonitor(
                connectivityManager = connectivityManager,
                onUnderlyingNetworkChanged = ::applyUnderlyingNetwork,
                onPhysicalNetworkSwitched = ::triggerNetworkResetAsync,
            )
        platformBridge =
            VpnPlatformBridge(
                selfPackageName = packageName,
                protectSocket = ::protect,
                createBuilder = { Builder() },
                onTunDescriptorOpened = { pfd ->
                    closeTunDescriptor()
                    tunDescriptor = pfd
                },
                networkMonitor = networkMonitor,
            )
        registerScreenStateReceiver()
        Timber.tag(TAG).i("TsubasaVpnService created")
    }

    override fun onStartCommand(
        intent: Intent?,
        flags: Int,
        startId: Int,
    ): Int {
        when (intent?.action) {
            VpnServiceContract.ACTION_STOP -> {
                serviceScope.launch { stopTunnelInternal(revoked = false) }
            }

            VpnServiceContract.ACTION_START, null -> {
                val filePath = intent?.getStringExtra(VpnServiceContract.EXTRA_CONFIG_FILE_PATH)
                val stored = runtimeConfigStore.readLaunchConfig(filePath)
                if (stored == null || stored.configJson.isBlank()) {
                    // Promote briefly before stopping to prevent ForegroundServiceDidNotStartInTimeException.
                    promoteForegroundForConnecting("", TsubasaConstants.OUTBOUND_MODE_RULE)
                    notificationController.stopForegroundAndClear(this)
                    Timber.tag(TAG).w("ACTION_START invoked without readable runtime config")
                    stopSelf()
                    return START_NOT_STICKY
                }
                val nodeName =
                    intent?.getStringExtra(VpnServiceContract.EXTRA_ACTIVE_NODE_NAME)?.ifBlank { null }
                        ?: stored.activeNodeName
                val mode =
                    intent?.getStringExtra(VpnServiceContract.EXTRA_OUTBOUND_MODE)?.ifBlank { null }
                        ?: stored.outboundMode
                val allowLan =
                    intent?.getBooleanExtra(VpnServiceContract.EXTRA_ALLOW_LAN, stored.allowLan)
                        ?: stored.allowLan
                promoteForegroundForConnecting(nodeName, mode)
                serviceScope.launch {
                    startTunnelInternal(stored.configJson, nodeName, mode, allowLan)
                }
            }
        }
        return START_NOT_STICKY
    }

    override fun onBind(intent: Intent?): IBinder? =
        if (intent?.action == VpnServiceContract.ACTION_BIND_CONTROL) {
            binder
        } else {
            super.onBind(intent)
        }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        val pressure = VpnMemoryPressureMapper.toCorePressureLevel(level) ?: return
        Timber.tag(TAG).w("onTrimMemory level=%d mapped to core pressure=%d", level, pressure)
        serviceScope.launch {
            val svc = activeService
            if (svc != null) {
                svc.handleMemoryPressure(pressure)
            } else {
                coreBridge.handleMemoryPressure(pressure)
            }
        }
    }

    override fun onRevoke() {
        Timber.tag(TAG).w("VPN permission revoked by system or another VPN app")
        serviceScope.launch { stopTunnelInternal(revoked = true) }
        super.onRevoke()
    }

    override fun onDestroy() {
        unregisterScreenStateReceiver()
        postStartReclaimJob?.cancel()
        telemetryJob?.cancel()
        networkMonitor.stop()
        closeActiveCoreService()
        closeTunDescriptor()
        persistStateMarker(stateMachine.markDisconnected())
        TsubasaTileService.requestListeningState(applicationContext)
        broadcaster.kill()
        serviceScope.cancel()
        Timber.tag(TAG).i("TsubasaVpnService destroyed")
        super.onDestroy()
    }

    private fun promoteForegroundForConnecting(
        activeNodeName: String,
        outboundMode: String,
    ) {
        notificationController.startForeground(
            service = this,
            update =
                NotificationUpdate(
                    state = VpnTunnelState.CONNECTING,
                    activeNodeName = activeNodeName,
                    outboundMode = outboundMode,
                ),
        )
    }

    private suspend fun startTunnelInternal(
        configJson: String,
        activeNodeName: String,
        outboundMode: String,
        allowLan: Boolean,
    ) {
        lifecycleMutex.withLock {
            postStartReclaimJob?.cancel()
            postStartReclaimJob = null
            telemetryJob?.cancel()
            telemetryJob = null
            memoryWatermarkPolicy.reset()
            closeActiveCoreService()
            closeTunDescriptor()
            networkMonitor.stop()

            val connecting = stateMachine.beginConnecting(activeNodeName, outboundMode)
            promoteForegroundForConnecting(connecting.activeNodeName, connecting.outboundMode)
            publishState(connecting)

            try {
                Timber.tag(TAG).i("starting tunnel node=%s mode=%s allowLan=%s", activeNodeName, outboundMode, allowLan)
                coreBridge.setup(VpnStoragePaths.defaultSetupOptions(applicationContext))
                val service = coreBridge.newService(configJson, platformBridge)
                activeService = service
                service.start()

                val connected = stateMachine.markConnected()
                notificationController.updateIfNeeded(
                    NotificationUpdate(
                        state = connected.state,
                        activeNodeName = connected.activeNodeName,
                        outboundMode = connected.outboundMode,
                    ),
                )
                publishState(connected)
                schedulePostStartMemoryReclaim()
                startTelemetryLoop()
                Timber.tag(TAG).i("tunnel connected node=%s", connected.activeNodeName)
            } catch (ex: CoreBridgeException) {
                handleStartFailure(ex)
            } catch (ex: IOException) {
                handleStartFailure(ex)
            } catch (ex: SecurityException) {
                handleStartFailure(ex)
            }
        }
    }

    private fun handleStartFailure(ex: Exception) {
        Timber.tag(TAG).e(ex, "failed to start tunnel")
        postStartReclaimJob?.cancel()
        postStartReclaimJob = null
        telemetryJob?.cancel()
        telemetryJob = null
        memoryWatermarkPolicy.reset()
        networkMonitor.stop()
        closeActiveCoreService()
        closeTunDescriptor()
        coreBridge.freeOSMemory()

        publishState(stateMachine.markDisconnected(ex.message ?: "VPN 启动失败"))
        notificationController.stopForegroundAndClear(this)
        stopSelf()
    }

    private suspend fun stopTunnelInternal(revoked: Boolean) {
        lifecycleMutex.withLock {
            postStartReclaimJob?.cancel()
            postStartReclaimJob = null
            telemetryJob?.cancel()
            telemetryJob = null
            memoryWatermarkPolicy.reset()
            publishState(stateMachine.beginDisconnecting())

            networkMonitor.stop()
            closeActiveCoreService()
            closeTunDescriptor()
            coreBridge.freeOSMemory()

            val disconnected = stateMachine.markDisconnected()
            if (revoked) {
                broadcaster.broadcastVpnRevoked()
            }
            publishState(disconnected)
            notificationController.stopForegroundAndClear(this)
            stopSelf()
            Timber.tag(TAG).i("tunnel stopped revoked=%s", revoked)
        }
    }

    private fun schedulePostStartMemoryReclaim() {
        postStartReclaimJob?.cancel()
        postStartReclaimJob =
            serviceScope.launch {
                delay(VpnMemoryWatermarkPolicy.POST_START_RECLAIM_DELAY_MS)
                if (activeService != null) {
                    coreBridge.freeOSMemory()
                }
            }
    }

    private fun resetVpnLogBuffer() {
        synchronized(logLock) {
            val fresh = TsubasaXLogRingBuffer(TsubasaConstants.LOG_RING_BUFFER_CAPACITY)
            vpnLogRingBuffer = fresh
            TsubasaXLogging.init(isDebug = BuildConfig.DEBUG, ringBuffer = fresh, rollingFileStore = vpnLogStore)
        }
    }

    private fun checkMemoryWatermarkIfDue(
        svc: ManagedCoreService,
        nowMs: Long,
    ) {
        val footprint = coreBridge.readProcessFootprint()
        when (memoryWatermarkPolicy.evaluate(footprint, nowMs)) {
            MemoryReclaimAction.NONE -> Unit
            MemoryReclaimAction.WARNING_AND_FREE -> {
                Timber.tag(TAG).i("memory watermark warning footprint=%d bytes, reclaiming", footprint)
                svc.handleMemoryPressure(CoreMemoryPressure.WARNING)
                coreBridge.freeOSMemory()
            }

            MemoryReclaimAction.CRITICAL_AND_FREE -> {
                Timber.tag(TAG).w("memory watermark critical footprint=%d bytes, reclaiming", footprint)
                svc.handleMemoryPressure(CoreMemoryPressure.CRITICAL)
                coreBridge.freeOSMemory()
            }
        }
    }

    private fun startTelemetryLoop() {
        telemetryJob?.cancel()
        telemetryJob =
            serviceScope.launch {
                var prevUp = -1L
                var prevDown = -1L
                var prevElapsedMs = SystemClock.elapsedRealtime()

                while (isActive) {
                    delay(TsubasaConstants.NOTIFICATION_THROTTLE_MS)
                    val svc = activeService ?: break
                    val nowMs = SystemClock.elapsedRealtime()
                    checkMemoryWatermarkIfDue(svc, nowMs)
                    val shouldPoll = isScreenInteractive.get() || broadcaster.hasActiveCallbacks()
                    if (!shouldPoll) {
                        prevElapsedMs = nowMs
                    } else {
                        try {
                            val rawJson = svc.statusSnapshotJson()
                            val snapshot = decodeStatusSnapshot(rawJson)
                            val sampleMs = SystemClock.elapsedRealtime()
                            val deltaMs = (sampleMs - prevElapsedMs).coerceAtLeast(1L)
                            val upSpeed = computeRateBps(prevUp, snapshot?.uploadTotal, deltaMs)
                            val downSpeed = computeRateBps(prevDown, snapshot?.downloadTotal, deltaMs)
                            if (snapshot != null) {
                                prevUp = snapshot.uploadTotal
                                prevDown = snapshot.downloadTotal
                            }
                            prevElapsedMs = sampleMs

                            val updated = stateMachine.updateTelemetry(snapshot, upSpeed, downSpeed)
                            broadcaster.broadcastTelemetry(rawJson, upSpeed, downSpeed)
                            notificationController.updateIfNeeded(
                                NotificationUpdate(
                                    state = updated.state,
                                    activeNodeName = updated.activeNodeName,
                                    outboundMode = updated.outboundMode,
                                    uploadSpeedBps = upSpeed,
                                    downloadSpeedBps = downSpeed,
                                    uploadTotalBytes = snapshot?.uploadTotal ?: 0L,
                                    downloadTotalBytes = snapshot?.downloadTotal ?: 0L,
                                ),
                            )
                        } catch (ex: CancellationException) {
                            throw ex
                        } catch (ex: CoreBridgeException) {
                            Timber.tag(TAG).w(ex, "telemetry polling error")
                        }
                    }
                }
            }
    }

    private fun computeRateBps(
        previousTotal: Long,
        currentTotal: Long?,
        deltaMs: Long,
    ): Long {
        if (currentTotal == null || previousTotal < 0L || currentTotal < previousTotal) {
            return 0L
        }
        return (currentTotal - previousTotal) * MILLIS_PER_SECOND / deltaMs
    }

    private fun decodeStatusSnapshot(rawJson: String): StatusSnapshot? {
        if (rawJson.isBlank()) return null
        return try {
            TsubasaJson.codec.decodeFromString<StatusSnapshot>(rawJson)
        } catch (ex: SerializationException) {
            Timber.tag(TAG).w(ex, "failed to decode status snapshot")
            null
        }
    }

    private fun applyUnderlyingNetwork(network: Network?) {
        try {
            if (network == null) {
                setUnderlyingNetworks(emptyArray())
            } else {
                setUnderlyingNetworks(arrayOf(network))
            }
        } catch (ex: SecurityException) {
            Timber.tag(TAG).w(ex, "setUnderlyingNetworks rejected by system")
        }
    }

    private fun triggerNetworkResetAsync() {
        serviceScope.launch {
            val svc = activeService ?: return@launch
            try {
                svc.resetNetwork()
            } catch (ex: CoreBridgeException) {
                Timber.tag(TAG).w(ex, "resetNetwork failed after physical network switch")
            }
        }
    }

    private fun closeActiveCoreService() {
        val svc = activeService ?: return
        activeService = null
        try {
            svc.close()
        } catch (ex: CoreBridgeException) {
            Timber.tag(TAG).w(ex, "error closing core BoxService")
        }
    }

    private fun closeTunDescriptor() {
        val pfd = tunDescriptor ?: return
        tunDescriptor = null
        try {
            pfd.close()
        } catch (ex: IOException) {
            Timber.tag(TAG).w(ex, "error closing TUN ParcelFileDescriptor")
        }
    }

    private fun publishState(snapshot: VpnServiceSnapshot) {
        persistStateMarker(snapshot)
        broadcaster.broadcastState(snapshot)
        TsubasaTileService.requestListeningState(applicationContext)
    }

    private fun persistStateMarker(snapshot: VpnServiceSnapshot) {
        runtimeConfigStore.writeStateMarker(
            RuntimeStateMarker(
                stateCode = snapshot.state.code,
                activeNodeName = snapshot.activeNodeName,
                outboundMode = snapshot.outboundMode,
                connectedSinceEpochMs = snapshot.connectedSinceEpochMs,
                lastError = snapshot.lastError,
                processId = Process.myPid(),
                updatedAtEpochMs = System.currentTimeMillis(),
            ),
        )
    }

    private fun registerScreenStateReceiver() {
        if (screenReceiverRegistered) return
        val filter =
            IntentFilter().apply {
                addAction(Intent.ACTION_SCREEN_ON)
                addAction(Intent.ACTION_SCREEN_OFF)
            }
        ContextCompat.registerReceiver(this, screenReceiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        screenReceiverRegistered = true
    }

    private fun unregisterScreenStateReceiver() {
        if (!screenReceiverRegistered) return
        screenReceiverRegistered = false
        try {
            unregisterReceiver(screenReceiver)
        } catch (ex: IllegalArgumentException) {
            Timber.tag(TAG).w(ex, "screen receiver already unregistered")
        }
    }

    companion object {
        private const val TAG = "TsubasaVpnService"
        private const val MILLIS_PER_SECOND = 1000L
    }
}
