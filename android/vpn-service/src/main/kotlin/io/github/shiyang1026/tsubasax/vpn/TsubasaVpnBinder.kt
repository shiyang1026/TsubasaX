package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeException
import io.github.shiyang1026.tsubasax.vpn.bridge.ManagedCoreService
import timber.log.Timber
import java.io.IOException

internal interface VpnBinderHost {
    val broadcaster: VpnCallbackBroadcaster

    fun currentSnapshot(): VpnServiceSnapshot

    fun activeCoreService(): ManagedCoreService?

    fun startTunnelFromFileAsync(
        configFilePath: String?,
        activeNodeName: String?,
        outboundMode: String?,
        allowLan: Boolean,
    )

    fun startTunnelAsync(
        configJson: String,
        activeNodeName: String,
        outboundMode: String,
        allowLan: Boolean,
    )

    fun stopTunnelAsync()

    fun onOutboundModeChanged(mode: String)

    fun onActiveNodeChanged(nodeName: String)

    fun readProcessFootprint(): Long

    fun getRecentLogsJson(limit: Int): String

    fun clearLogs()
}

// Translates non-parcelable checked/core exceptions into IllegalStateException so Binder marshals them
// cleanly to callers instead of logging "Uncaught remote exception" in JavaBinder.
internal inline fun <T> runSafeBinderCall(block: () -> T): T =
    try {
        block()
    } catch (ex: CoreBridgeException) {
        val safeMsg = TsubasaXLogging.redactUri(ex.message ?: "VPN core operation failed")
        Timber.tag("TsubasaVpnBinder").w("core bridge error translated for AIDL: %s", safeMsg)
        throw IllegalStateException(safeMsg)
    } catch (ex: IOException) {
        val safeMsg = TsubasaXLogging.redactUri(ex.message ?: "VPN I/O operation failed")
        Timber.tag("TsubasaVpnBinder").w("io error translated for AIDL: %s", safeMsg)
        throw IllegalStateException(safeMsg)
    }

// Method count is fixed by ITsubasaVpnService.aidl IPC contract.
@Suppress("TooManyFunctions")
internal class TsubasaVpnBinder(
    private val host: VpnBinderHost,
) : ITsubasaVpnService.Stub() {
    override fun registerCallback(callback: ITsubasaVpnCallback?) =
        runSafeBinderCall { host.broadcaster.register(callback) }

    override fun unregisterCallback(callback: ITsubasaVpnCallback?) =
        runSafeBinderCall { host.broadcaster.unregister(callback) }

    override fun startTunnelFromFile(
        configFilePath: String?,
        activeNodeName: String?,
        outboundMode: String?,
        allowLan: Boolean,
    ) = runSafeBinderCall {
        host.startTunnelFromFileAsync(configFilePath, activeNodeName, outboundMode, allowLan)
    }

    override fun startTunnel(
        configJson: String?,
        activeNodeName: String?,
        outboundMode: String?,
        allowLan: Boolean,
    ) = runSafeBinderCall {
        val content = configJson?.takeIf { it.isNotBlank() } ?: throw IllegalArgumentException("configJson is blank")
        val mode = outboundMode?.ifBlank { null } ?: TsubasaConstants.OUTBOUND_MODE_RULE
        host.startTunnelAsync(content, activeNodeName.orEmpty(), mode, allowLan)
    }

    override fun stopTunnel() = runSafeBinderCall { host.stopTunnelAsync() }

    override fun getTunnelState(): Int = runSafeBinderCall { host.currentSnapshot().state.code }

    override fun getActiveNodeName(): String = runSafeBinderCall { host.currentSnapshot().activeNodeName }

    override fun getOutboundMode(): String = runSafeBinderCall { host.currentSnapshot().outboundMode }

    override fun getConnectedSinceEpochMs(): Long = runSafeBinderCall { host.currentSnapshot().connectedSinceEpochMs }

    override fun getLastError(): String? = runSafeBinderCall { host.currentSnapshot().lastError }

    override fun getStatusSnapshotJson(): String =
        runSafeBinderCall { host.activeCoreService()?.statusSnapshotJson().orEmpty() }

    override fun getGroupsSnapshotJson(): String =
        runSafeBinderCall { host.activeCoreService()?.groupsSnapshotJson() ?: """{"groups":[]}""" }

    override fun getConnectionsSnapshotJson(limit: Int): String =
        runSafeBinderCall { host.activeCoreService()?.connectionsSnapshotJson(limit) ?: """{"connections":[]}""" }

    override fun setOutboundMode(mode: String?) =
        runSafeBinderCall {
            val value = mode?.trim().orEmpty()
            require(value.isNotEmpty()) { "mode must not be empty" }
            checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }.setOutboundMode(value)
            host.onOutboundModeChanged(value)
        }

    override fun selectOutbound(
        groupTag: String?,
        outboundTag: String?,
    ) = runSafeBinderCall {
        val group = groupTag?.trim().orEmpty()
        val outbound = outboundTag?.trim().orEmpty()
        require(group.isNotEmpty() && outbound.isNotEmpty()) { "groupTag and outboundTag are required" }
        checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }.selectOutbound(group, outbound)
        if (group == TsubasaConstants.GROUP_DEFAULT) {
            host.onActiveNodeChanged(outbound)
        }
    }

    override fun closeConnection(connectionId: String?) =
        runSafeBinderCall {
            val id = connectionId?.trim().orEmpty()
            require(id.isNotEmpty()) { "connectionId must not be empty" }
            checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }.closeConnection(id)
        }

    override fun closeAllConnections() =
        runSafeBinderCall { checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }.closeAllConnections() }

    override fun closeMatchingConnectionsJson(requestJson: String?): String =
        runSafeBinderCall {
            val req = requestJson?.takeIf { it.isNotBlank() } ?: "{}"
            checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }.closeMatchingConnectionsJson(req)
        }

    override fun urlTestOutbound(
        tag: String?,
        testUrl: String?,
        timeoutMs: Int,
    ): Int =
        runSafeBinderCall {
            val outboundTag = tag?.trim().orEmpty()
            require(outboundTag.isNotEmpty()) { "tag must not be empty" }
            val probeUrl = testUrl?.ifBlank { null } ?: TsubasaConstants.DEFAULT_URL_TEST
            checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }
                .urlTestOutbound(outboundTag, probeUrl, timeoutMs)
        }

    override fun urlTestGroupJson(
        groupTag: String?,
        testUrl: String?,
        timeoutMs: Int,
    ): String =
        runSafeBinderCall {
            val group = groupTag?.trim().orEmpty()
            require(group.isNotEmpty()) { "groupTag must not be empty" }
            val probeUrl = testUrl?.ifBlank { null } ?: TsubasaConstants.DEFAULT_URL_TEST
            checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }
                .urlTestGroupJson(group, probeUrl, timeoutMs)
        }

    override fun tryRuleJson(
        domain: String?,
        ip: String?,
        network: String?,
        process: String?,
        port: Int,
    ): String =
        runSafeBinderCall {
            checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }.tryRuleJson(
                domain = domain.orEmpty(),
                ip = ip.orEmpty(),
                network = network.orEmpty(),
                process = process.orEmpty(),
                port = port,
            )
        }

    override fun getDnsDecisionsJson(limit: Int): String =
        runSafeBinderCall { host.activeCoreService()?.dnsDecisionsJson(limit) ?: """{"decisions":[]}""" }

    override fun invokeControlRoute(
        method: String?,
        pathAndQuery: String?,
        bodyJson: String?,
    ): String =
        runSafeBinderCall {
            val httpMethod = method?.trim().orEmpty()
            val route = pathAndQuery?.trim().orEmpty()
            require(httpMethod.isNotEmpty() && route.isNotEmpty()) { "method and pathAndQuery are required" }
            checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }
                .invokeControlRoute(httpMethod, route, bodyJson.orEmpty())
        }

    override fun resetNetwork() =
        runSafeBinderCall { checkNotNull(host.activeCoreService()) { SERVICE_NOT_RUNNING }.resetNetwork() }

    override fun readVpnProcessFootprint(): Long = runSafeBinderCall { host.readProcessFootprint() }

    override fun getRecentLogs(limit: Int): String = runSafeBinderCall { host.getRecentLogsJson(limit) }

    override fun clearLogs() = runSafeBinderCall { host.clearLogs() }

    companion object {
        private const val SERVICE_NOT_RUNNING = "VPN core service is not running"
    }
}
