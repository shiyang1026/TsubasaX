package io.github.shiyang1026.tsubasax.ui.viewmodel

import android.os.Build
import androidx.lifecycle.ViewModel
import androidx.lifecycle.ViewModelProvider
import androidx.lifecycle.viewModelScope
import io.github.shiyang1026.tsubasax.AppContainer
import io.github.shiyang1026.tsubasax.BuildConfig
import io.github.shiyang1026.tsubasax.data.storage.ConfigRecoveryReason
import io.github.shiyang1026.tsubasax.data.storage.SecureConfigStore
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogRingBuffer
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppLanguagePreference
import io.github.shiyang1026.tsubasax.model.ThemeMode
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.VpnLifecycleState
import io.github.shiyang1026.tsubasax.vpn.VpnRuntimeBridge
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.Job
import kotlinx.coroutines.delay
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.isActive
import kotlinx.coroutines.launch
import timber.log.Timber

class MainViewModel(
    private val container: AppContainer,
    private val configStore: SecureConfigStore = container.configStore,
    private val vpnBridge: VpnRuntimeBridge = container.vpnBridge,
    private val logRingBuffer: TsubasaXLogRingBuffer = container.logRingBuffer,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val clockMillis: () -> Long = System::currentTimeMillis,
) : ViewModel() {
    private val _uiState = MutableStateFlow(MainUiState())
    val uiState: StateFlow<MainUiState> = _uiState.asStateFlow()

    private val speedHistoryBuffer = SpeedHistoryBuffer()
    private val actionGuard = ConnectionActionGuard(clockMillis = clockMillis)
    private val telemetryDecodeMonitor = TelemetryDecodeMonitor()
    private var pollingJob: Job? = null

    @Volatile
    private var logsTabVisible: Boolean = false

    @Volatile
    private var machinesTabVisible: Boolean = false

    private val actionHost: ViewModelActionHost =
        object : ViewModelActionHost {
            override fun currentState(): MainUiState = _uiState.value

            override fun updateState(transform: (MainUiState) -> MainUiState) {
                _uiState.update(transform)
            }

            override suspend fun mutateConfig(
                reloadIfConnected: Boolean,
                transform: (AppConfig) -> AppConfig,
            ): AppConfig = this@MainViewModel.mutateConfig(reloadIfConnected, transform)

            override suspend fun clearAllConfig() {
                configStore.clearAll()
            }

            override fun showMessage(message: String) {
                this@MainViewModel.showMessage(message)
            }
        }

    val nodeActions: NodeAndSubscriptionActions =
        NodeAndSubscriptionActions(
            scope = viewModelScope,
            vpnBridge = vpnBridge,
            subscriptionFetcher = container.subscriptionFetcher,
            host = actionHost,
            ioDispatcher = ioDispatcher,
        )

    val opsActions: ObservabilityAndSettingsActions =
        ObservabilityAndSettingsActions(
            scope = viewModelScope,
            container = container,
            host = actionHost,
            ioDispatcher = ioDispatcher,
        )

    val meshActions: MeshActions =
        MeshActions(
            scope = viewModelScope,
            vpnBridge = vpnBridge,
            host = actionHost,
            ioDispatcher = ioDispatcher,
        )

    val updateActions: AppUpdateActions =
        AppUpdateActions(
            scope = viewModelScope,
            fetcher = container.appUpdateFetcher,
            host = actionHost,
            currentVersion = BuildConfig.VERSION_NAME,
            supportedAbis = Build.SUPPORTED_ABIS.toList(),
            updatesDir = container.updatesDir(),
            ioDispatcher = ioDispatcher,
        )

    init {
        vpnBridge.tunnel.bind()
        observeConfig()
        observeRecoveryEvents()
        observeRuntimeStatus()
    }

    override fun onCleared() {
        pollingJob?.cancel()
        vpnBridge.tunnel.unbind()
        super.onCleared()
    }

    fun startForegroundPolling() {
        if (pollingJob?.isActive == true) return
        pollingJob =
            viewModelScope.launch {
                while (isActive) {
                    pollLiveTelemetryOnce()
                    delay(POLL_INTERVAL_MS)
                }
            }
    }

    fun stopForegroundPolling() {
        pollingJob?.cancel()
        pollingJob = null
    }

    fun setLogsTabVisible(visible: Boolean) {
        logsTabVisible = visible
        if (visible && !_uiState.value.logsPaused) {
            viewModelScope.launch { refreshMergedLogsOnce() }
        }
    }

    fun setMachinesTabVisible(visible: Boolean) {
        machinesTabVisible = visible
        if (visible && _uiState.value.runtimeStatus.isConnected) {
            meshActions.refreshStatus(silent = false)
        }
    }

    fun requestStartOrStop(
        isVpnPrepared: Boolean,
        onNeedVpnPermission: () -> Unit,
    ) {
        val current = _uiState.value
        val state = current.runtimeStatus.state
        if (!actionGuard.tryAcquire(state)) return
        if (current.runtimeStatus.isConnected) {
            stopActiveVpn()
            return
        }
        if (!current.canStartTunnel) {
            actionGuard.release()
            showMessage("请先在节点页添加节点，或在设备页开启组网")
            return
        }
        if (!isVpnPrepared) {
            actionGuard.release()
            onNeedVpnPermission()
            return
        }
        startVpnAfterPermissionGranted()
    }

    fun startVpnAfterPermissionGranted(configOverride: AppConfig? = null) {
        _uiState.update { it.copy(vpnPermissionDenied = false) }
        viewModelScope.launch {
            try {
                val cfg = configOverride ?: _uiState.value.config
                vpnBridge.tunnel.startVpn(cfg).onFailure { err ->
                    Timber.tag(LOG_TAG).w("Start VPN failed: %s", err.message)
                    showMessage("启动隧道失败: ${err.message ?: "未知错误"}")
                }
            } finally {
                actionGuard.release()
            }
        }
    }

    fun enableMeshAndConnect(
        isVpnPrepared: Boolean,
        onNeedVpnPermission: () -> Unit,
    ) {
        val current = _uiState.value
        val state = current.runtimeStatus.state
        if (!actionGuard.tryAcquire(state)) return
        if (current.runtimeStatus.isConnected) {
            actionGuard.release()
            return
        }
        viewModelScope.launch {
            val targetConfig =
                try {
                    if (!current.config.mesh.enabled) {
                        val updated = configStore.update { cfg -> cfg.copy(mesh = cfg.mesh.copy(enabled = true)) }
                        _uiState.update { it.copy(configLoaded = true, config = updated) }
                        updated
                    } else {
                        current.config
                    }
                } catch (ex: Exception) {
                    actionGuard.release()
                    Timber.tag(LOG_TAG).w("Enable mesh before connect failed: %s", ex.message)
                    showMessage("启用组网配置失败: ${ex.message ?: "未知错误"}")
                    return@launch
                }
            if (!isVpnPrepared) {
                actionGuard.release()
                onNeedVpnPermission()
                return@launch
            }
            startVpnAfterPermissionGranted(configOverride = targetConfig)
        }
    }

    fun onVpnPermissionDenied() {
        actionGuard.release()
        _uiState.update { it.copy(vpnPermissionDenied = true) }
        showMessage("未授予 VPN 权限，无法建立系统隧道")
    }

    fun dismissVpnPermissionBanner() {
        _uiState.update { it.copy(vpnPermissionDenied = false) }
    }

    fun setOutboundMode(mode: String) {
        viewModelScope.launch {
            mutateConfig(false) { cfg -> cfg.copy(outboundMode = mode) }
            if (_uiState.value.runtimeStatus.isConnected) {
                vpnBridge.tunnel.setOutboundMode(mode).onFailure { err ->
                    showMessage("切换分流模式失败: ${err.message ?: "未知错误"}")
                }
            }
        }
    }

    fun completeOnboarding() {
        viewModelScope.launch {
            mutateConfig(false) { cfg -> cfg.copy(onboardingCompleted = true) }
        }
    }

    fun updateTheme(
        themeMode: ThemeMode,
        dynamicColor: Boolean,
    ) {
        viewModelScope.launch {
            mutateConfig(false) { cfg -> cfg.copy(themeMode = themeMode, dynamicColor = dynamicColor) }
        }
    }

    fun updateAppLanguage(language: String) {
        val normalized = AppLanguagePreference.normalize(language)
        viewModelScope.launch {
            mutateConfig(false) { cfg -> cfg.copy(appLanguage = normalized) }
        }
    }

    fun dismissRecoveryBanner() {
        _uiState.update { it.copy(recoveryBanner = null) }
    }

    fun consumeSnackbar() {
        _uiState.update { it.copy(snackbarMessage = null) }
    }

    fun showMessage(message: String) {
        _uiState.update { it.copy(snackbarMessage = message) }
    }

    private fun stopActiveVpn() {
        viewModelScope.launch {
            try {
                vpnBridge.tunnel.stopVpn().onFailure { err ->
                    showMessage("断开失败: ${err.message ?: "未知错误"}")
                }
                speedHistoryBuffer.reset()
                _uiState.update {
                    it.copy(
                        speedHistory = emptyList(),
                        currentUploadBps = 0L,
                        currentDownloadBps = 0L,
                        sessionDurationSeconds = 0L,
                    )
                }
            } finally {
                actionGuard.release()
            }
        }
    }

    private fun observeConfig() {
        viewModelScope.launch {
            configStore.configFlow.collect { cfg ->
                _uiState.update { it.copy(configLoaded = true, config = cfg) }
            }
        }
    }

    private fun observeRecoveryEvents() {
        viewModelScope.launch {
            configStore.lastRecoveryEvent.collect { event ->
                if (event != null) {
                    val banner =
                        when (event.reason) {
                            ConfigRecoveryReason.RESTORED_FROM_LAST_GOOD ->
                                "主配置文件损坏，已自动从上次可用备份恢复。"
                            ConfigRecoveryReason.RESET_TO_DEFAULT ->
                                "配置文件不可读，已重置为默认配置。"
                        }
                    _uiState.update { it.copy(recoveryBanner = banner) }
                }
            }
        }
    }

    private fun observeRuntimeStatus() {
        viewModelScope.launch {
            var previousState = _uiState.value.runtimeStatus.state
            vpnBridge.tunnel.runtimeStatus.collect { status ->
                val isDisconnected = status.state == VpnLifecycleState.DISCONNECTED
                val isReloading = status.state == VpnLifecycleState.CONNECTING
                if (isDisconnected) {
                    speedHistoryBuffer.reset()
                }
                _uiState.update { cur ->
                    val elapsed =
                        status.connectedSinceEpochMillis?.let { since ->
                            ((clockMillis() - since) / 1000L).coerceAtLeast(0L)
                        } ?: 0L
                    cur.copy(
                        runtimeStatus = status,
                        sessionDurationSeconds = if (status.isConnected) elapsed else 0L,
                        speedHistory = if (status.isConnected) cur.speedHistory else emptyList(),
                        currentUploadBps = if (status.isConnected) cur.currentUploadBps else 0L,
                        currentDownloadBps = if (status.isConnected) cur.currentDownloadBps else 0L,
                        meshStatus =
                            when {
                                status.isConnected || isReloading -> cur.meshStatus
                                else -> null
                            },
                        nodeThingsByName = if (status.isConnected) cur.nodeThingsByName else emptyMap(),
                        remoteMachinesByName = if (status.isConnected) cur.remoteMachinesByName else emptyMap(),
                        pendingForceSwitch = if (status.isConnected) cur.pendingForceSwitch else null,
                    )
                }
                val becameConnected = status.isConnected && previousState != VpnLifecycleState.CONNECTED
                previousState = status.state
                if (becameConnected && (machinesTabVisible || _uiState.value.config.mesh.enabled)) {
                    meshActions.refreshStatus(silent = true)
                }
            }
        }
    }

    private suspend fun mutateConfig(
        reloadIfConnected: Boolean,
        transform: (AppConfig) -> AppConfig,
    ): AppConfig {
        val updated = configStore.update(transform)
        if (reloadIfConnected && _uiState.value.runtimeStatus.isConnected) {
            vpnBridge.tunnel.reloadVpn(updated).onFailure { err ->
                Timber.tag(LOG_TAG).w("Reload VPN failed: %s", err.message)
                showMessage("配置已保存，热重载失败: ${err.message ?: "请手动重连"}")
            }
        }
        return updated
    }

    private suspend fun pollLiveTelemetryOnce() {
        val current = _uiState.value
        if (logsTabVisible && !current.logsPaused) {
            refreshMergedLogsOnce()
        }
        if (!current.runtimeStatus.isConnected) return

        val now = clockMillis()
        val elapsed =
            current.runtimeStatus.connectedSinceEpochMillis?.let { since ->
                ((now - since) / 1000L).coerceAtLeast(0L)
            } ?: current.sessionDurationSeconds

        val status = vpnBridge.observability.fetchStatusSnapshot().getOrNull()
        telemetryDecodeMonitor.inspect(status)
        val groups = vpnBridge.observability.fetchGroupsSnapshot().getOrNull()
        val connections = vpnBridge.observability.fetchConnectionsSnapshot().getOrNull()
        val dns = vpnBridge.observability.fetchDnsDecisions().getOrNull()
        val meshSnap =
            if (machinesTabVisible && current.config.mesh.enabled) {
                vpnBridge.mesh.fetchStatus().getOrNull()
            } else {
                null
            }

        val sample =
            if (status != null) {
                val history = status.trafficHistory
                if (history != null && (history.up.isNotEmpty() || history.down.isNotEmpty())) {
                    val seeded = speedHistoryBuffer.seedFromHistory(history.up, history.down)
                    seeded.lastOrNull() ?: SpeedSample(0L, 0L)
                } else {
                    speedHistoryBuffer.recordTotals(status.uploadTotal, status.downloadTotal, now)
                }
            } else {
                SpeedSample(current.currentUploadBps, current.currentDownloadBps)
            }

        val mergedDelays =
            buildMap {
                putAll(current.nodeDelaysMs)
                groups?.groups?.forEach { group -> putAll(group.delays) }
            }

        _uiState.update { state ->
            state.copy(
                statusSnapshot = status ?: state.statusSnapshot,
                groupsSnapshot = groups ?: state.groupsSnapshot,
                connectionsSnapshot = connections ?: state.connectionsSnapshot,
                dnsDecisionsSnapshot = dns ?: state.dnsDecisionsSnapshot,
                meshStatus = meshSnap ?: state.meshStatus,
                speedHistory = speedHistoryBuffer.snapshot(),
                currentUploadBps = sample.uploadBytesPerSec,
                currentDownloadBps = sample.downloadBytesPerSec,
                sessionDurationSeconds = elapsed,
                nodeDelaysMs = mergedDelays,
            )
        }
    }

    private suspend fun refreshMergedLogsOnce() {
        val mainLogs = logRingBuffer.snapshot()
        val vpnLogs = vpnBridge.observability.fetchRecentVpnLogs().getOrDefault(emptyList())
        val merged =
            mergeAndDeduplicateLogs(
                primary = mainLogs,
                secondary = vpnLogs,
                maxCount = TsubasaConstants.LOG_RING_BUFFER_CAPACITY,
            )
        _uiState.update { it.copy(logEntries = merged) }
    }

    class Factory(
        private val container: AppContainer,
    ) : ViewModelProvider.Factory {
        @Suppress("UNCHECKED_CAST")
        override fun <T : ViewModel> create(modelClass: Class<T>): T = MainViewModel(container) as T
    }

    companion object {
        private const val POLL_INTERVAL_MS = 1000L
        private const val LOG_TAG = "MainViewModel"
    }
}

internal fun mergeAndDeduplicateLogs(
    primary: List<TsubasaXLogEntry>,
    secondary: List<TsubasaXLogEntry>,
    maxCount: Int,
): List<TsubasaXLogEntry> {
    if (primary.isEmpty() && secondary.isEmpty()) return emptyList()
    val seen = LinkedHashSet<TsubasaXLogEntry>(primary.size + secondary.size)
    seen.addAll(primary)
    seen.addAll(secondary)
    val sorted = seen.sortedBy { it.timestamp }
    return if (sorted.size > maxCount) sorted.takeLast(maxCount) else sorted
}
