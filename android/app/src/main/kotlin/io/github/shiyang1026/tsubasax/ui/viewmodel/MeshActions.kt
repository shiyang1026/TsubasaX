package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppMeshExitInput
import io.github.shiyang1026.tsubasax.model.MeshChangeRequest
import io.github.shiyang1026.tsubasax.model.MeshCreateRequest
import io.github.shiyang1026.tsubasax.model.MeshInviteRequest
import io.github.shiyang1026.tsubasax.model.MeshJoinRequest
import io.github.shiyang1026.tsubasax.model.MeshLeaveRequest
import io.github.shiyang1026.tsubasax.model.MeshNodeNameValidator
import io.github.shiyang1026.tsubasax.model.MeshRevokeRequest
import io.github.shiyang1026.tsubasax.model.MeshShareRequest
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.MeshApiErrorCode
import io.github.shiyang1026.tsubasax.vpn.MeshApiException
import io.github.shiyang1026.tsubasax.vpn.MeshErrorParser
import io.github.shiyang1026.tsubasax.vpn.VpnLifecycleState
import io.github.shiyang1026.tsubasax.vpn.VpnRuntimeBridge
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.coroutines.withTimeoutOrNull
import timber.log.Timber

object MeshConfigHelper {
    fun defaultExitTag(
        exitNode: String,
        viaNode: String? = null,
    ): String {
        val cleanExit = exitNode.trim()
        val cleanVia = viaNode?.trim().orEmpty()
        return if (cleanVia.isEmpty()) "mesh-$cleanExit" else "mesh-$cleanVia-$cleanExit"
    }

    fun upsertExit(
        config: AppConfig,
        exit: AppMeshExitInput,
    ): AppConfig {
        val cleanTag = exit.tag.trim()
        if (cleanTag.isEmpty() || exit.exitNode.trim().isEmpty()) return config
        val normalized =
            exit.copy(
                tag = cleanTag,
                exitNode = exit.exitNode.trim(),
                viaNode = exit.viaNode?.trim()?.ifEmpty { null },
            )
        val updated = config.mesh.exits.toMutableList()
        val existingIdx =
            updated.indexOfFirst {
                it.tag == cleanTag ||
                    (it.exitNode == normalized.exitNode && it.viaNode == normalized.viaNode)
            }
        if (existingIdx >= 0) {
            updated[existingIdx] = normalized
        } else {
            updated.add(normalized)
        }
        return config.copy(mesh = config.mesh.copy(enabled = true, exits = updated))
    }

    fun removeExit(
        config: AppConfig,
        tag: String,
    ): AppConfig =
        config.copy(
            mesh = config.mesh.copy(exits = config.mesh.exits.filterNot { it.tag == tag }),
        )

    fun toggleExit(
        config: AppConfig,
        tag: String,
        enabled: Boolean,
    ): AppConfig =
        config.copy(
            mesh =
                config.mesh.copy(
                    exits =
                        config.mesh.exits.map { item ->
                            if (item.tag == tag) item.copy(enabled = enabled) else item
                        },
                ),
        )
}

class MeshActions(
    private val scope: CoroutineScope,
    private val vpnBridge: VpnRuntimeBridge,
    private val host: ViewModelActionHost,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
    private val reloadReadyTimeoutMs: Long = DEFAULT_MESH_RELOAD_TIMEOUT_MS,
    private val reloadPollIntervalMs: Long = DEFAULT_MESH_RELOAD_POLL_MS,
) {
    val remote: MeshRemoteActions =
        MeshRemoteActions(
            scope = scope,
            meshGateway = vpnBridge.mesh,
            host = host,
            ioDispatcher = ioDispatcher,
        )

    fun refreshStatus(silent: Boolean = false) {
        val current = host.currentState()
        if (!current.runtimeStatus.isConnected) {
            host.updateState { it.copy(meshStatus = null, isMeshLoading = false, meshError = null) }
            return
        }
        if (!silent) {
            host.updateState { it.copy(isMeshLoading = true, meshError = null) }
        }
        scope.launch {
            val result = withContext(ioDispatcher) { vpnBridge.mesh.fetchStatus() }
            result
                .onSuccess { status ->
                    host.updateState {
                        it.copy(meshStatus = status, isMeshLoading = false, meshError = null)
                    }
                }.onFailure { err ->
                    val safe = TsubasaXLogging.redactUri(err.message ?: "获取设备网络状态失败")
                    Timber.tag(LOG_TAG).w("fetchStatus failed: %s", safe)
                    host.updateState {
                        it.copy(
                            isMeshLoading = false,
                            meshError = if (silent) it.meshError else safe,
                        )
                    }
                }
        }
    }

    fun setMeshEnabled(enabled: Boolean) {
        scope.launch {
            val current = host.currentState()
            val turningOffMeshOnly = !enabled && current.config.allActiveNodes().isEmpty()
            host.mutateConfig(reloadIfConnected = !turningOffMeshOnly) { cfg ->
                cfg.copy(mesh = cfg.mesh.copy(enabled = enabled))
            }
            if (!enabled) {
                if (turningOffMeshOnly && current.runtimeStatus.isConnected) {
                    vpnBridge.tunnel.stopVpn()
                }
                host.updateState { it.copy(meshStatus = null, meshError = null) }
            }
            host.showMessage(if (enabled) "已开启组网功能" else "已关闭组网功能")
        }
    }

    fun setEnableDht(enabled: Boolean) {
        scope.launch {
            host.mutateConfig(reloadIfConnected = true) { cfg ->
                cfg.copy(mesh = cfg.mesh.copy(enableDht = enabled))
            }
            host.showMessage(if (enabled) "已开启无服务器穿透" else "已关闭无服务器穿透")
        }
    }

    fun createNetwork(
        deviceName: String,
        can: String = "",
        onResult: ((Result<Unit>) -> Unit)? = null,
    ) {
        val cleanName = deviceName.trim()
        runMeshMutation("创建网络失败", onResult) {
            if (cleanName.isNotEmpty()) {
                requireValidNodeName(cleanName)
            }
            val autoEnabled = ensureMeshConfigReady()
            val resp =
                try {
                    vpnBridge.mesh
                        .createNetwork(
                            MeshCreateRequest(
                                name = cleanName.ifEmpty { null },
                                can = can.trim().ifEmpty { null },
                            ),
                        ).getOrThrow()
                } catch (ex: Exception) {
                    if (autoEnabled) {
                        rollbackAutoEnabledMesh()
                    }
                    throw ex
                }
            host.updateState { it.copy(pendingOwnerKeyReveal = resp) }
            Timber.tag(LOG_TAG).i(
                "event=mesh_network_created node=%s network=%s",
                resp.name,
                resp.network,
            )
            host.showMessage("已创建网络并加入本机 ${resp.name}")
            refreshStatus(silent = true)
        }
    }

    fun joinNetwork(
        line: String,
        deviceName: String = "",
        onResult: ((Result<Unit>) -> Unit)? = null,
    ) {
        val cleanLine = line.trim()
        if (cleanLine.isEmpty()) {
            val err =
                MeshApiException(
                    code = MeshApiErrorCode.INVALID_JOIN_LINE,
                    userMessage = "请输入邀请码或分享码",
                )
            host.showMessage(err.message.orEmpty())
            onResult?.invoke(Result.failure(err))
            return
        }
        val cleanName = deviceName.trim()
        runMeshMutation("加入网络失败", onResult) {
            if (cleanName.isNotEmpty()) {
                requireValidNodeName(cleanName)
            }
            val autoEnabled = ensureMeshConfigReady()
            val resp =
                try {
                    vpnBridge.mesh
                        .join(
                            MeshJoinRequest(
                                line = cleanLine,
                                name = cleanName.ifEmpty { null },
                            ),
                        ).getOrThrow()
                } catch (ex: Exception) {
                    if (autoEnabled) {
                        rollbackAutoEnabledMesh()
                    }
                    throw ex
                }
            val label = if (resp.kind == "share") "已接收临时分享" else "已加入设备网络"
            Timber.tag(LOG_TAG).i(
                "event=mesh_network_joined kind=%s network_id=%s node=%s",
                resp.kind,
                resp.id,
                resp.name,
            )
            host.showMessage("$label（${resp.name.ifBlank { resp.id }}）")
            refreshStatus(silent = true)
        }
    }

    fun inviteDevice(
        role: String,
        ownerKey: String = "",
        onResult: ((Result<Unit>) -> Unit)? = null,
    ) {
        runMeshMutation("生成邀请码失败", onResult) {
            val resp =
                vpnBridge.mesh
                    .invite(
                        MeshInviteRequest(
                            can = role.trim().ifEmpty { null },
                            ownerKey = ownerKey.trim().ifEmpty { null },
                        ),
                    ).getOrThrow()
            val isServerRole = role.trim().equals("server", ignoreCase = true)
            host.updateState {
                it.copy(
                    pendingShareCode =
                        MeshShareCodeDisplay(
                            title = "设备邀请码（24 小时有效）",
                            code = resp.line,
                            subtitle = "新设备可扫描二维码或粘贴邀请码加入当前网络。",
                            isServerInvite = isServerRole,
                        ),
                )
            }
            Timber.tag(LOG_TAG).i("event=mesh_invite_issued role=%s", role.trim())
            refreshStatus(silent = true)
        }
    }

    fun shareNodeTargets(
        targets: List<String>,
        title: String,
        ownerKey: String = "",
        onResult: ((Result<Unit>) -> Unit)? = null,
    ) {
        val cleaned = targets.map { it.trim() }.filter { it.isNotEmpty() }
        if (cleaned.isEmpty()) {
            val err =
                MeshApiException(
                    code = MeshApiErrorCode.INVALID_REQUEST,
                    userMessage = "请选择至少一个分享目标",
                )
            host.showMessage(err.message.orEmpty())
            onResult?.invoke(Result.failure(err))
            return
        }
        runMeshMutation("生成临时分享失败", onResult) {
            val resp =
                vpnBridge.mesh
                    .share(
                        MeshShareRequest(
                            targets = cleaned,
                            ownerKey = ownerKey.trim().ifEmpty { null },
                        ),
                    ).getOrThrow()
            host.updateState {
                it.copy(
                    pendingShareCode =
                        MeshShareCodeDisplay(
                            title = title,
                            code = resp.line,
                            subtitle = "24 小时临时分享，可随时在设备页吊销。",
                        ),
                )
            }
            Timber.tag(LOG_TAG).i("event=mesh_share_issued target_count=%d", cleaned.size)
            refreshStatus(silent = true)
        }
    }

    fun changeNode(
        who: String,
        name: String,
        can: String,
        behindCidrs: List<String>? = null,
        ownerKey: String = "",
        onResult: ((Result<Unit>) -> Unit)? = null,
    ) {
        val cleanWho = who.trim()
        if (cleanWho.isEmpty()) return
        val cleanName = name.trim()
        runMeshMutation("更新设备配置失败", onResult) {
            if (cleanName.isNotEmpty()) {
                requireValidNodeName(cleanName)
            }
            vpnBridge.mesh
                .changeNode(
                    MeshChangeRequest(
                        who = cleanWho,
                        name = cleanName.ifEmpty { null },
                        can = can.trim().ifEmpty { null },
                        behind = behindCidrs,
                        ownerKey = ownerKey.trim().ifEmpty { null },
                    ),
                ).getOrThrow()
            Timber.tag(LOG_TAG).i(
                "event=mesh_node_changed target=%s behind_count=%d",
                cleanWho,
                behindCidrs?.size ?: 0,
            )
            host.showMessage("已更新设备配置")
            refreshStatus(silent = true)
        }
    }

    fun revokeTarget(
        who: String,
        ownerKey: String = "",
        onResult: ((Result<Unit>) -> Unit)? = null,
    ) {
        val cleanWho = who.trim()
        if (cleanWho.isEmpty()) return
        runMeshMutation("吊销失败", onResult) {
            vpnBridge.mesh
                .revoke(
                    MeshRevokeRequest(
                        who = cleanWho,
                        ownerKey = ownerKey.trim().ifEmpty { null },
                    ),
                ).getOrThrow()
            Timber.tag(LOG_TAG).w("event=mesh_revoked target=%s", cleanWho)
            host.showMessage("已吊销访问权限")
            refreshStatus(silent = true)
        }
    }

    fun leaveNetwork(
        networkId: String = TsubasaConstants.MESH_PRIMARY_NETWORK_ID,
        onResult: ((Result<Unit>) -> Unit)? = null,
    ) {
        val targetId = networkId.trim().ifEmpty { TsubasaConstants.MESH_PRIMARY_NETWORK_ID }
        runMeshMutation("退出网络失败", onResult) {
            vpnBridge.mesh.leave(MeshLeaveRequest(id = targetId)).getOrThrow()
            val label =
                if (targetId == TsubasaConstants.MESH_PRIMARY_NETWORK_ID) {
                    "已退出当前设备网络"
                } else {
                    "已移除该临时分享"
                }
            Timber.tag(LOG_TAG).i("event=mesh_left network_id=%s", targetId)
            host.showMessage(label)
            refreshStatus(silent = true)
        }
    }

    fun loadNodeThings(
        nodeName: String,
        networkId: String? = null,
    ) {
        val target = nodeName.trim()
        if (target.isEmpty() || !host.currentState().runtimeStatus.isConnected) return
        host.updateState { it.copy(loadingThingsNode = target, nodeThingsError = null) }
        scope.launch {
            val result = withContext(ioDispatcher) { vpnBridge.mesh.fetchNodeThings(target, networkId) }
            result
                .onSuccess { resp ->
                    Timber.tag(LOG_TAG).i(
                        "event=mesh_things_queried node=%s service_count=%d",
                        target,
                        resp.things.size,
                    )
                    host.updateState { cur ->
                        cur.copy(
                            nodeThingsByName = cur.nodeThingsByName + (target to resp.things),
                            loadingThingsNode = if (cur.loadingThingsNode == target) null else cur.loadingThingsNode,
                            nodeThingsError = null,
                        )
                    }
                }.onFailure { err ->
                    val safe = TsubasaXLogging.redactUri(err.message ?: "获取远端服务清单失败")
                    Timber.tag(LOG_TAG).w("event=mesh_things_query_failed node=%s err=%s", target, safe)
                    host.updateState { cur ->
                        cur.copy(
                            loadingThingsNode = if (cur.loadingThingsNode == target) null else cur.loadingThingsNode,
                            nodeThingsError = safe,
                        )
                    }
                }
        }
    }

    fun addMeshExit(
        exitNode: String,
        viaNode: String? = null,
    ) {
        val cleanExit = exitNode.trim()
        if (cleanExit.isEmpty()) return
        val cleanVia = viaNode?.trim()?.ifEmpty { null }
        val tag = MeshConfigHelper.defaultExitTag(cleanExit, cleanVia)
        scope.launch {
            host.mutateConfig(reloadIfConnected = true) { cfg ->
                MeshConfigHelper.upsertExit(
                    cfg,
                    AppMeshExitInput(
                        tag = tag,
                        exitNode = cleanExit,
                        viaNode = cleanVia,
                        enabled = true,
                    ),
                )
            }
            Timber.tag(LOG_TAG).i(
                "event=mesh_exit_added tag=%s exit_node=%s via_node=%s",
                tag,
                cleanExit,
                cleanVia.orEmpty(),
            )
            host.showMessage("已添加代理出口 $tag，可在「节点」页策略组中切换使用")
        }
    }

    fun removeMeshExit(tag: String) {
        scope.launch {
            host.mutateConfig(reloadIfConnected = true) { cfg ->
                MeshConfigHelper.removeExit(cfg, tag)
            }
            Timber.tag(LOG_TAG).i("event=mesh_exit_removed tag=%s", tag)
            host.showMessage("已移除代理出口 $tag")
        }
    }

    fun toggleMeshExit(
        tag: String,
        enabled: Boolean,
    ) {
        scope.launch {
            host.mutateConfig(reloadIfConnected = true) { cfg ->
                MeshConfigHelper.toggleExit(cfg, tag, enabled)
            }
        }
    }

    fun dismissOwnerKeyReveal() {
        host.updateState { it.copy(pendingOwnerKeyReveal = null) }
    }

    fun dismissShareCode() {
        host.updateState { it.copy(pendingShareCode = null) }
    }

    private fun requireValidNodeName(name: String) {
        val validation = MeshNodeNameValidator.validate(name)
        if (!validation.isValid) {
            throw MeshApiException(
                code = MeshApiErrorCode.INVALID_NODE_NAME,
                detail = "invalid mesh node name \"$name\"",
                suggestion = validation.suggestion,
                userMessage =
                    MeshErrorParser.defaultMessageFor(
                        code = MeshApiErrorCode.INVALID_NODE_NAME,
                        detail = name,
                        suggestion = validation.suggestion,
                    ),
            )
        }
    }

    private suspend fun ensureMeshConfigReady(): Boolean {
        val current = host.currentState()
        if (!current.runtimeStatus.isConnected) {
            throw MeshApiException(
                code = MeshApiErrorCode.SERVICE_NOT_RUNNING,
                userMessage =
                    MeshErrorParser.defaultMessageFor(MeshApiErrorCode.SERVICE_NOT_RUNNING, "", null),
            )
        }
        if (current.config.mesh.enabled) {
            return false
        }
        val alreadyConfigured =
            vpnBridge.mesh
                .fetchStatus()
                .getOrNull()
                ?.configured == true
        host.mutateConfig(reloadIfConnected = !alreadyConfigured) { cfg ->
            cfg.copy(mesh = cfg.mesh.copy(enabled = true))
        }
        if (alreadyConfigured) {
            return true
        }
        val ready = waitForMeshConfigured()
        if (!ready) {
            rollbackAutoEnabledMesh()
            throw MeshApiException(
                code = MeshApiErrorCode.MESH_NOT_CONFIGURED,
                userMessage = "启用组网并重载隧道超时或失败，已自动回滚配置，请确认隧道状态后重试",
            )
        }
        return true
    }

    private suspend fun waitForMeshConfigured(): Boolean =
        withTimeoutOrNull(reloadReadyTimeoutMs) {
            var sawReloading = false
            while (true) {
                val rt = vpnBridge.tunnel.runtimeStatus.value
                val currentUi = host.currentState().runtimeStatus
                val effective = if (rt.state != VpnLifecycleState.DISCONNECTED) rt else currentUi
                if (effective.state == VpnLifecycleState.CONNECTING) {
                    sawReloading = true
                } else if (effective.state == VpnLifecycleState.DISCONNECTED && sawReloading) {
                    return@withTimeoutOrNull false
                } else if (effective.isConnected) {
                    val status = vpnBridge.mesh.fetchStatus().getOrNull()
                    if (status?.configured == true) {
                        return@withTimeoutOrNull true
                    }
                }
                delay(reloadPollIntervalMs)
            }
            @Suppress("UNREACHABLE_CODE")
            false
        } == true

    private suspend fun rollbackAutoEnabledMesh() {
        try {
            host.mutateConfig(reloadIfConnected = false) { cfg ->
                cfg.copy(mesh = cfg.mesh.copy(enabled = false))
            }
        } catch (ex: Exception) {
            Timber.tag(LOG_TAG).w("event=mesh_enable_rollback_failed err=%s", ex.message)
        }
    }

    private fun runMeshMutation(
        errorPrefix: String,
        onResult: ((Result<Unit>) -> Unit)? = null,
        block: suspend () -> Unit,
    ) {
        if (host.currentState().isMeshMutating) return
        host.updateState { it.copy(isMeshMutating = true, meshError = null) }
        scope.launch {
            var outcome: Result<Unit> = Result.success(Unit)
            try {
                withContext(ioDispatcher) { block() }
            } catch (ex: CancellationException) {
                throw ex
            } catch (ex: Exception) {
                val mapped = MeshErrorParser.parseException(ex)
                val safe = TsubasaXLogging.redactUri(mapped.message ?: "操作失败")
                Timber.tag(LOG_TAG).w("%s: %s", errorPrefix, safe)
                host.updateState { it.copy(meshError = safe) }
                host.showMessage("$errorPrefix: $safe")
                outcome = Result.failure(mapped)
            } finally {
                host.updateState { it.copy(isMeshMutating = false) }
            }
            onResult?.invoke(outcome)
        }
    }

    companion object {
        private const val LOG_TAG = "MeshActions"
        private const val DEFAULT_MESH_RELOAD_TIMEOUT_MS = 12_000L
        private const val DEFAULT_MESH_RELOAD_POLL_MS = 250L
    }
}
