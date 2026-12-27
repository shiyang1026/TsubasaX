package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.AppProfileResponse
import io.github.shiyang1026.tsubasax.model.BackupValidationResult
import io.github.shiyang1026.tsubasax.model.CloseConnectionsResult
import io.github.shiyang1026.tsubasax.model.ConnectionRuleMatcher
import io.github.shiyang1026.tsubasax.model.ConnectionsSnapshot
import io.github.shiyang1026.tsubasax.model.DnsDecisionsSnapshot
import io.github.shiyang1026.tsubasax.model.GroupsSnapshot
import io.github.shiyang1026.tsubasax.model.MeshChangeRequest
import io.github.shiyang1026.tsubasax.model.MeshCreateRequest
import io.github.shiyang1026.tsubasax.model.MeshCreateResponse
import io.github.shiyang1026.tsubasax.model.MeshInviteRequest
import io.github.shiyang1026.tsubasax.model.MeshInviteResponse
import io.github.shiyang1026.tsubasax.model.MeshJoinRequest
import io.github.shiyang1026.tsubasax.model.MeshJoinResponse
import io.github.shiyang1026.tsubasax.model.MeshLeaveRequest
import io.github.shiyang1026.tsubasax.model.MeshLeaveResponse
import io.github.shiyang1026.tsubasax.model.MeshNodeThingsResponse
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerObservation
import io.github.shiyang1026.tsubasax.model.MeshRemoteStatus
import io.github.shiyang1026.tsubasax.model.MeshRemoteSwitchResult
import io.github.shiyang1026.tsubasax.model.MeshRevokeRequest
import io.github.shiyang1026.tsubasax.model.MeshRevokeResponse
import io.github.shiyang1026.tsubasax.model.MeshShareRequest
import io.github.shiyang1026.tsubasax.model.MeshShareResponse
import io.github.shiyang1026.tsubasax.model.MeshStatusResponse
import io.github.shiyang1026.tsubasax.model.RuleTryResult
import io.github.shiyang1026.tsubasax.model.RulesetStatusResponse
import io.github.shiyang1026.tsubasax.model.RulesetSyncResponse
import io.github.shiyang1026.tsubasax.model.SelectorSwitchResult
import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaParsedNode
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow

enum class VpnLifecycleState {
    DISCONNECTED,
    AUTHORIZING,
    CONNECTING,
    CONNECTED,
    DEGRADED,
    DISCONNECTING,
    RECOVERING,
}

data class VpnRuntimeStatus(
    val state: VpnLifecycleState = VpnLifecycleState.DISCONNECTED,
    val connectedSinceEpochMillis: Long? = null,
    val lastError: String? = null,
) {
    val isConnected: Boolean
        get() = state == VpnLifecycleState.CONNECTED || state == VpnLifecycleState.DEGRADED

    val isTransitioning: Boolean
        get() =
            state == VpnLifecycleState.AUTHORIZING ||
                state == VpnLifecycleState.CONNECTING ||
                state == VpnLifecycleState.DISCONNECTING ||
                state == VpnLifecycleState.RECOVERING
}

interface VpnTunnelGateway {
    val runtimeStatus: StateFlow<VpnRuntimeStatus>

    fun bind()

    fun unbind()

    suspend fun startVpn(config: AppConfig): Result<Unit>

    suspend fun stopVpn(): Result<Unit>

    suspend fun reloadVpn(config: AppConfig): Result<Unit>

    suspend fun setOutboundMode(mode: String): Result<Unit>

    suspend fun selectOutbound(
        groupTag: String,
        outboundTag: String,
    ): Result<Unit>

    suspend fun switchSelectorOutbound(
        groupTag: String,
        outboundTag: String,
        prewarm: Boolean = true,
        force: Boolean = false,
        timeoutMs: Int = TsubasaConstants.DEFAULT_SELECTOR_SWITCH_TIMEOUT_MS,
    ): Result<SelectorSwitchResult>

    suspend fun urlTestGroup(
        groupTag: String,
        testUrl: String,
        timeoutMs: Int = 5000,
    ): Result<Map<String, Int>>

    suspend fun onTrimMemory(level: Int)
}

interface VpnObservabilityGateway {
    suspend fun fetchStatusSnapshot(): Result<StatusSnapshot>

    suspend fun fetchGroupsSnapshot(): Result<GroupsSnapshot>

    suspend fun fetchConnectionsSnapshot(limit: Int = 200): Result<ConnectionsSnapshot>

    suspend fun closeConnection(connectionId: String): Result<Unit>

    suspend fun closeAllConnections(): Result<Unit>

    suspend fun closeMatchingConnections(matcher: ConnectionRuleMatcher): Result<CloseConnectionsResult>

    suspend fun tryRule(
        domain: String,
        ip: String,
        network: String,
        port: Int,
    ): Result<RuleTryResult>

    suspend fun fetchDnsDecisions(limit: Int = 200): Result<DnsDecisionsSnapshot>

    suspend fun fetchRecentVpnLogs(limit: Int = 500): Result<List<TsubasaXLogEntry>>

    suspend fun clearVpnLogs(): Result<Unit>
}

interface CoreSsotGateway {
    suspend fun offlineProbeDelays(
        config: AppConfig,
        targetNodes: List<String> = emptyList(),
    ): Result<Map<String, Int>>

    suspend fun parseTsubasaUri(uri: String): Result<TsubasaParsedNode>

    suspend fun parseTsubasaSubscription(rawBody: ByteArray): Result<List<TsubasaParsedNode>>

    suspend fun validateNode(node: AppNodeInput): Result<AppNodeInput>

    suspend fun formatNodeUri(node: AppNodeInput): Result<String>

    suspend fun derivePsk(password: String): Result<String>

    suspend fun buildCoreProfile(config: AppConfig): Result<AppProfileResponse>

    suspend fun exportConfigBackupJson(
        config: AppConfig,
        includeCredentials: Boolean,
        appVersion: String,
    ): Result<String>

    suspend fun validateConfigBackupJson(rawJson: String): Result<BackupValidationResult>

    suspend fun ensureBaselineRulesets(): Result<RulesetStatusResponse>

    suspend fun syncRulesets(
        config: AppConfig,
        tags: List<String> = emptyList(),
    ): Result<RulesetSyncResponse>

    suspend fun deleteCustomRuleset(tag: String): Result<Unit>
}

interface MeshControlGateway {
    suspend fun fetchStatus(): Result<MeshStatusResponse>

    suspend fun createNetwork(request: MeshCreateRequest): Result<MeshCreateResponse>

    suspend fun join(request: MeshJoinRequest): Result<MeshJoinResponse>

    suspend fun invite(request: MeshInviteRequest): Result<MeshInviteResponse>

    suspend fun share(request: MeshShareRequest): Result<MeshShareResponse>

    suspend fun changeNode(request: MeshChangeRequest): Result<Unit>

    suspend fun revoke(request: MeshRevokeRequest): Result<MeshRevokeResponse>

    suspend fun leave(request: MeshLeaveRequest): Result<MeshLeaveResponse>

    suspend fun fetchNodeThings(
        nodeName: String,
        networkId: String? = null,
    ): Result<MeshNodeThingsResponse>

    suspend fun getRemoteStatus(
        nodeName: String,
        networkId: String? = null,
    ): Result<MeshRemoteStatus>

    suspend fun getRemoteProxies(
        nodeName: String,
        networkId: String? = null,
    ): Result<GroupsSnapshot>

    suspend fun getRemoteConnections(
        nodeName: String,
        networkId: String? = null,
    ): Result<ConnectionsSnapshot>

    suspend fun getRemoteServerObservation(
        nodeName: String,
        networkId: String? = null,
    ): Result<MeshRemoteServerObservation>

    suspend fun switchRemoteOutbound(
        nodeName: String,
        group: String,
        target: String,
        networkId: String? = null,
        prewarm: Boolean = true,
        force: Boolean = false,
    ): Result<MeshRemoteSwitchResult>
}

data class VpnRuntimeBridge(
    val tunnel: VpnTunnelGateway,
    val observability: VpnObservabilityGateway,
    val ssot: CoreSsotGateway,
    val mesh: MeshControlGateway = FallbackMeshControlGateway(),
)

open class FallbackTunnelGateway : VpnTunnelGateway {
    private val _runtimeStatus = MutableStateFlow(VpnRuntimeStatus())
    override val runtimeStatus: StateFlow<VpnRuntimeStatus> = _runtimeStatus.asStateFlow()

    override fun bind() = Unit

    override fun unbind() = Unit

    override suspend fun startVpn(config: AppConfig): Result<Unit> = notLinked()

    override suspend fun stopVpn(): Result<Unit> {
        _runtimeStatus.value = VpnRuntimeStatus(state = VpnLifecycleState.DISCONNECTED)
        return Result.success(Unit)
    }

    override suspend fun reloadVpn(config: AppConfig): Result<Unit> = notLinked()

    override suspend fun setOutboundMode(mode: String): Result<Unit> = notLinked()

    override suspend fun selectOutbound(
        groupTag: String,
        outboundTag: String,
    ): Result<Unit> = notLinked()

    override suspend fun switchSelectorOutbound(
        groupTag: String,
        outboundTag: String,
        prewarm: Boolean,
        force: Boolean,
        timeoutMs: Int,
    ): Result<SelectorSwitchResult> = notLinked()

    override suspend fun urlTestGroup(
        groupTag: String,
        testUrl: String,
        timeoutMs: Int,
    ): Result<Map<String, Int>> = notLinked()

    override suspend fun onTrimMemory(level: Int) = Unit
}

open class FallbackObservabilityGateway : VpnObservabilityGateway {
    override suspend fun fetchStatusSnapshot(): Result<StatusSnapshot> = notLinked()

    override suspend fun fetchGroupsSnapshot(): Result<GroupsSnapshot> = notLinked()

    override suspend fun fetchConnectionsSnapshot(limit: Int): Result<ConnectionsSnapshot> = notLinked()

    override suspend fun closeConnection(connectionId: String): Result<Unit> = notLinked()

    override suspend fun closeAllConnections(): Result<Unit> = notLinked()

    override suspend fun closeMatchingConnections(matcher: ConnectionRuleMatcher): Result<CloseConnectionsResult> =
        notLinked()

    override suspend fun tryRule(
        domain: String,
        ip: String,
        network: String,
        port: Int,
    ): Result<RuleTryResult> = notLinked()

    override suspend fun fetchDnsDecisions(limit: Int): Result<DnsDecisionsSnapshot> = notLinked()

    override suspend fun fetchRecentVpnLogs(limit: Int): Result<List<TsubasaXLogEntry>> = Result.success(emptyList())

    override suspend fun clearVpnLogs(): Result<Unit> = Result.success(Unit)
}

open class FallbackCoreSsotGateway : CoreSsotGateway {
    override suspend fun offlineProbeDelays(
        config: AppConfig,
        targetNodes: List<String>,
    ): Result<Map<String, Int>> = notLinked()

    override suspend fun parseTsubasaUri(uri: String): Result<TsubasaParsedNode> = notLinked()

    override suspend fun parseTsubasaSubscription(rawBody: ByteArray): Result<List<TsubasaParsedNode>> = notLinked()

    override suspend fun validateNode(node: AppNodeInput): Result<AppNodeInput> = Result.success(node)

    override suspend fun formatNodeUri(node: AppNodeInput): Result<String> = notLinked()

    override suspend fun derivePsk(password: String): Result<String> = notLinked()

    override suspend fun buildCoreProfile(config: AppConfig): Result<AppProfileResponse> = notLinked()

    override suspend fun exportConfigBackupJson(
        config: AppConfig,
        includeCredentials: Boolean,
        appVersion: String,
    ): Result<String> = notLinked()

    override suspend fun validateConfigBackupJson(rawJson: String): Result<BackupValidationResult> = notLinked()

    override suspend fun ensureBaselineRulesets(): Result<RulesetStatusResponse> = notLinked()

    override suspend fun syncRulesets(
        config: AppConfig,
        tags: List<String>,
    ): Result<RulesetSyncResponse> = notLinked()

    override suspend fun deleteCustomRuleset(tag: String): Result<Unit> = notLinked()
}

open class FallbackMeshControlGateway : MeshControlGateway {
    override suspend fun fetchStatus(): Result<MeshStatusResponse> = notLinked()

    override suspend fun createNetwork(request: MeshCreateRequest): Result<MeshCreateResponse> = notLinked()

    override suspend fun join(request: MeshJoinRequest): Result<MeshJoinResponse> = notLinked()

    override suspend fun invite(request: MeshInviteRequest): Result<MeshInviteResponse> = notLinked()

    override suspend fun share(request: MeshShareRequest): Result<MeshShareResponse> = notLinked()

    override suspend fun changeNode(request: MeshChangeRequest): Result<Unit> = notLinked()

    override suspend fun revoke(request: MeshRevokeRequest): Result<MeshRevokeResponse> = notLinked()

    override suspend fun leave(request: MeshLeaveRequest): Result<MeshLeaveResponse> = notLinked()

    override suspend fun fetchNodeThings(
        nodeName: String,
        networkId: String?,
    ): Result<MeshNodeThingsResponse> = notLinked()

    override suspend fun getRemoteStatus(
        nodeName: String,
        networkId: String?,
    ): Result<MeshRemoteStatus> = notLinked()

    override suspend fun getRemoteProxies(
        nodeName: String,
        networkId: String?,
    ): Result<GroupsSnapshot> = notLinked()

    override suspend fun getRemoteConnections(
        nodeName: String,
        networkId: String?,
    ): Result<ConnectionsSnapshot> = notLinked()

    override suspend fun getRemoteServerObservation(
        nodeName: String,
        networkId: String?,
    ): Result<MeshRemoteServerObservation> = notLinked()

    override suspend fun switchRemoteOutbound(
        nodeName: String,
        group: String,
        target: String,
        networkId: String?,
        prewarm: Boolean,
        force: Boolean,
    ): Result<MeshRemoteSwitchResult> = notLinked()
}

private fun <T> notLinked(): Result<T> = Result.failure(IllegalStateException("VPN 服务与核心桥接尚未就绪"))
