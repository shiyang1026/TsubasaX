package io.github.shiyang1026.tsubasax.vpn

import android.content.Context
import android.content.Intent
import android.os.RemoteException
import androidx.core.content.ContextCompat
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.model.CloseConnectionsResult
import io.github.shiyang1026.tsubasax.model.ConnectionRuleMatcher
import io.github.shiyang1026.tsubasax.model.ConnectionsSnapshot
import io.github.shiyang1026.tsubasax.model.DnsDecisionsSnapshot
import io.github.shiyang1026.tsubasax.model.GroupsSnapshot
import io.github.shiyang1026.tsubasax.model.RuleTryResult
import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.update
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import timber.log.Timber
import java.io.IOException

class TsubasaVpnClient(
    context: Context,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    private val appContext = context.applicationContext
    private val runtimeConfigStore = RuntimeConfigStore.forContext(appContext)
    private val clientScope = CoroutineScope(SupervisorJob() + ioDispatcher)

    private val _snapshot = MutableStateFlow(VpnServiceSnapshot())
    val snapshot: StateFlow<VpnServiceSnapshot> = _snapshot.asStateFlow()

    private val remoteCallback: ITsubasaVpnCallback =
        object : ITsubasaVpnCallback.Stub() {
            override fun onStateChanged(
                stateCode: Int,
                activeNodeName: String?,
                outboundMode: String?,
                connectedSinceEpochMs: Long,
                lastError: String?,
            ) {
                val state = VpnTunnelState.fromCode(stateCode)
                _snapshot.update { current ->
                    current.copy(
                        state = state,
                        activeNodeName = activeNodeName.orEmpty(),
                        outboundMode = outboundMode?.ifBlank { null } ?: current.outboundMode,
                        connectedSinceEpochMs = connectedSinceEpochMs,
                        uploadSpeedBps = if (state == VpnTunnelState.CONNECTED) current.uploadSpeedBps else 0L,
                        downloadSpeedBps = if (state == VpnTunnelState.CONNECTED) current.downloadSpeedBps else 0L,
                        statusSnapshot = if (state == VpnTunnelState.CONNECTED) current.statusSnapshot else null,
                        lastError = lastError?.ifBlank { null },
                        serviceBound = connectionManager.currentService() != null,
                    )
                }
            }

            override fun onTelemetryUpdated(
                statusSnapshotJson: String?,
                uploadSpeedBps: Long,
                downloadSpeedBps: Long,
            ) {
                val parsed = decodeIpcOptional<StatusSnapshot>(statusSnapshotJson, TAG)
                _snapshot.update { current ->
                    current.copy(
                        activeNodeName = parsed?.selectedDefault?.ifBlank { null } ?: current.activeNodeName,
                        outboundMode = parsed?.mode?.ifBlank { null } ?: current.outboundMode,
                        uploadSpeedBps = uploadSpeedBps.coerceAtLeast(0L),
                        downloadSpeedBps = downloadSpeedBps.coerceAtLeast(0L),
                        statusSnapshot = parsed ?: current.statusSnapshot,
                    )
                }
            }

            override fun onVpnRevoked() {
                _snapshot.update { current ->
                    current.copy(
                        state = VpnTunnelState.DISCONNECTED,
                        connectedSinceEpochMs = 0L,
                        uploadSpeedBps = 0L,
                        downloadSpeedBps = 0L,
                        statusSnapshot = null,
                        lastError = "VPN 权限已被系统撤销",
                    )
                }
            }
        }

    private val connectionManager: VpnServiceConnectionManager =
        VpnServiceConnectionManager(
            appContext = appContext,
            scope = clientScope,
            remoteCallback = remoteCallback,
            onConnected = { proxy ->
                _snapshot.update { it.copy(serviceBound = true) }
                clientScope.launch { syncFromService(proxy) }
            },
            onDisconnected = {
                _snapshot.update { current ->
                    current.copy(
                        state = VpnTunnelState.DISCONNECTED,
                        connectedSinceEpochMs = 0L,
                        uploadSpeedBps = 0L,
                        downloadSpeedBps = 0L,
                        statusSnapshot = null,
                        serviceBound = false,
                    )
                }
            },
        )

    fun bind() {
        connectionManager.bind()
    }

    fun unbind() {
        connectionManager.unbind()
    }

    suspend fun startTunnel(
        configJson: String,
        activeNodeName: String,
        outboundMode: String = TsubasaConstants.OUTBOUND_MODE_RULE,
        allowLan: Boolean = false,
    ) = withContext(ioDispatcher) {
        val writtenFile =
            runtimeConfigStore.writeLaunchConfig(
                RuntimeLaunchConfig(
                    configJson = configJson,
                    activeNodeName = activeNodeName,
                    outboundMode = outboundMode,
                    allowLan = allowLan,
                    savedAtEpochMs = System.currentTimeMillis(),
                ),
            )
        _snapshot.update {
            it.copy(
                state = VpnTunnelState.CONNECTING,
                activeNodeName = activeNodeName,
                outboundMode = outboundMode,
                lastError = null,
            )
        }
        val startIntent =
            Intent(appContext, TsubasaVpnService::class.java).apply {
                action = VpnServiceContract.ACTION_START
                putExtra(VpnServiceContract.EXTRA_CONFIG_FILE_PATH, writtenFile.absolutePath)
                putExtra(VpnServiceContract.EXTRA_ACTIVE_NODE_NAME, activeNodeName)
                putExtra(VpnServiceContract.EXTRA_OUTBOUND_MODE, outboundMode)
                putExtra(VpnServiceContract.EXTRA_ALLOW_LAN, allowLan)
            }
        try {
            ContextCompat.startForegroundService(appContext, startIntent)
        } catch (ex: Exception) {
            _snapshot.update {
                it.copy(
                    state = VpnTunnelState.DISCONNECTED,
                    lastError = ex.message ?: "启动前台 VPN 服务失败",
                )
            }
            throw ex
        }
        bind()
    }

    suspend fun stopTunnel() =
        withContext(ioDispatcher) {
            val current = connectionManager.currentService()
            if (current != null) {
                try {
                    current.stopTunnel()
                    return@withContext
                } catch (ex: RemoteException) {
                    Timber.tag(TAG).w(ex, "AIDL stopTunnel failed, falling back to intent")
                }
            }
            val stopIntent =
                Intent(appContext, TsubasaVpnService::class.java).apply {
                    action = VpnServiceContract.ACTION_STOP
                }
            appContext.startService(stopIntent)
        }

    suspend fun resetNetwork() = withBoundService { svc -> svc.resetNetwork() }

    suspend fun fetchStatusSnapshot(): StatusSnapshot? =
        withBoundService { svc -> decodeIpcOptional<StatusSnapshot>(svc.statusSnapshotJson, TAG) }

    suspend fun fetchGroupsSnapshot(): GroupsSnapshot =
        withBoundService { svc -> decodeIpcOrDefault(svc.groupsSnapshotJson, GroupsSnapshot(), TAG) }

    suspend fun fetchConnectionsSnapshot(limit: Int = DEFAULT_QUERY_LIMIT): ConnectionsSnapshot =
        withBoundService { svc ->
            decodeIpcOrDefault(svc.getConnectionsSnapshotJson(limit), ConnectionsSnapshot(), TAG)
        }

    suspend fun setOutboundMode(mode: String) = withBoundService { svc -> svc.setOutboundMode(mode) }

    suspend fun selectOutbound(
        groupTag: String,
        outboundTag: String,
    ) = withBoundService { svc -> svc.selectOutbound(groupTag, outboundTag) }

    suspend fun closeConnection(connectionId: String) = withBoundService { svc -> svc.closeConnection(connectionId) }

    suspend fun closeAllConnections() = withBoundService { svc -> svc.closeAllConnections() }

    suspend fun closeMatchingConnections(matcher: ConnectionRuleMatcher): CloseConnectionsResult =
        withBoundService { svc ->
            val reqJson = TsubasaJson.codec.encodeToString(matcher)
            decodeIpcOrDefault(svc.closeMatchingConnectionsJson(reqJson), CloseConnectionsResult(), TAG)
        }

    suspend fun urlTestOutbound(
        tag: String,
        testUrl: String = TsubasaConstants.DEFAULT_URL_TEST,
        timeoutMs: Int = DEFAULT_URL_TEST_TIMEOUT_MS,
    ): Int = withBoundService { svc -> svc.urlTestOutbound(tag, testUrl, timeoutMs) }

    suspend fun urlTestGroup(
        groupTag: String,
        testUrl: String = TsubasaConstants.DEFAULT_URL_TEST,
        timeoutMs: Int = DEFAULT_URL_TEST_TIMEOUT_MS,
    ): Map<String, Int> =
        withBoundService { svc ->
            decodeIpcOrDefault(svc.urlTestGroupJson(groupTag, testUrl, timeoutMs), emptyMap(), TAG)
        }

    suspend fun tryRule(
        domain: String = "",
        ip: String = "",
        network: String = "tcp",
        process: String = "",
        port: Int = DEFAULT_TRY_RULE_PORT,
    ): RuleTryResult =
        withBoundService { svc ->
            decodeIpcOrDefault(svc.tryRuleJson(domain, ip, network, process, port), RuleTryResult(), TAG)
        }

    suspend fun fetchDnsDecisions(limit: Int = DEFAULT_QUERY_LIMIT): DnsDecisionsSnapshot =
        withBoundService { svc -> decodeIpcOrDefault(svc.getDnsDecisionsJson(limit), DnsDecisionsSnapshot(), TAG) }

    suspend fun invokeControlRoute(
        method: String,
        pathAndQuery: String,
        bodyJson: String = "",
    ): String = withBoundService { svc -> svc.invokeControlRoute(method, pathAndQuery, bodyJson) }

    suspend fun readVpnProcessFootprint(): Long = withBoundService { svc -> svc.readVpnProcessFootprint() }

    suspend fun fetchRecentLogs(limit: Int = DEFAULT_LOG_LIMIT): List<TsubasaXLogEntry> =
        withBoundService { svc -> VpnLogCodec.decode(svc.getRecentLogs(limit)) }

    suspend fun clearVpnLogs() = withBoundService { svc -> svc.clearLogs() }

    private suspend fun <T> withBoundService(block: (ITsubasaVpnService) -> T): T =
        withContext(ioDispatcher) {
            val svc = connectionManager.ensureBound()
            try {
                block(svc)
            } catch (ex: RemoteException) {
                throw IOException("VPN IPC call failed: ${ex.message}", ex)
            }
        }

    private fun syncFromService(proxy: ITsubasaVpnService) {
        try {
            val state = VpnTunnelState.fromCode(proxy.tunnelState)
            val status =
                if (state == VpnTunnelState.CONNECTED) {
                    decodeIpcOptional<StatusSnapshot>(proxy.statusSnapshotJson, TAG)
                } else {
                    null
                }
            _snapshot.update { current ->
                current.copy(
                    state = state,
                    activeNodeName = proxy.activeNodeName.orEmpty(),
                    outboundMode = proxy.outboundMode?.ifBlank { null } ?: current.outboundMode,
                    connectedSinceEpochMs = proxy.connectedSinceEpochMs,
                    statusSnapshot = status,
                    lastError = proxy.lastError?.ifBlank { null },
                    serviceBound = true,
                )
            }
        } catch (ex: RemoteException) {
            Timber.tag(TAG).w(ex, "failed to sync initial state from TsubasaVpnService")
        }
    }

    companion object {
        private const val TAG = "TsubasaVpnClient"
        private const val DEFAULT_QUERY_LIMIT = 200
        private const val DEFAULT_LOG_LIMIT = 500
        private const val DEFAULT_URL_TEST_TIMEOUT_MS = 5000
        private const val DEFAULT_TRY_RULE_PORT = 443
    }
}
