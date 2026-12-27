package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.vpn.MeshControlGateway
import io.github.shiyang1026.tsubasax.vpn.MeshRemoteManageDisabledException
import io.github.shiyang1026.tsubasax.vpn.MeshRemoteNotFoundException
import io.github.shiyang1026.tsubasax.vpn.MeshRemoteSwitchRolledBackException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext

class MeshRemoteActions(
    private val scope: CoroutineScope,
    private val meshGateway: MeshControlGateway,
    private val host: ViewModelActionHost,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    fun loadRemoteSnapshot(
        nodeName: String,
        networkId: String? = null,
    ) {
        val target = nodeName.trim()
        if (target.isEmpty() || !host.currentState().runtimeStatus.isConnected) return
        updateNodeSnapshot(target) { prev ->
            prev.copy(isLoading = true, error = null)
        }
        scope.launch {
            val statusRes = withContext(ioDispatcher) { meshGateway.getRemoteStatus(target, networkId) }
            val status =
                statusRes.getOrElse { err ->
                    if (err is MeshRemoteNotFoundException) {
                        loadServerFallback(target, networkId, err)
                    } else {
                        handleQueryFailure(target, err)
                    }
                    return@launch
                }
            val groupsRes = withContext(ioDispatcher) { meshGateway.getRemoteProxies(target, networkId) }
            val connsRes = withContext(ioDispatcher) { meshGateway.getRemoteConnections(target, networkId) }
            updateNodeSnapshot(target) { prev ->
                prev.copy(
                    status = status,
                    groups = groupsRes.getOrNull()?.groups ?: prev.groups,
                    connections = connsRes.getOrNull() ?: prev.connections,
                    serverObservation = null,
                    isLoading = false,
                    remoteManageDisabled = false,
                    error = null,
                )
            }
        }
    }

    private suspend fun loadServerFallback(
        target: String,
        networkId: String?,
        originalError: Throwable,
    ) {
        val serverRes =
            withContext(ioDispatcher) {
                meshGateway.getRemoteServerObservation(target, networkId)
            }
        serverRes
            .onSuccess { observation ->
                updateNodeSnapshot(target) { prev ->
                    prev.copy(
                        status = null,
                        groups = emptyList(),
                        connections = null,
                        serverObservation = observation,
                        isLoading = false,
                        remoteManageDisabled = false,
                        error = null,
                    )
                }
            }.onFailure { fallbackErr ->
                val reported =
                    if (fallbackErr is MeshRemoteManageDisabledException) fallbackErr else originalError
                handleQueryFailure(target, reported)
            }
    }

    fun switchRemoteOutbound(
        nodeName: String,
        group: String,
        targetOutbound: String,
        networkId: String? = null,
    ) {
        val cleanNode = nodeName.trim()
        val cleanGroup = group.trim()
        val cleanTarget = targetOutbound.trim()
        if (cleanNode.isEmpty() || cleanGroup.isEmpty() || cleanTarget.isEmpty()) return
        if (!host.currentState().runtimeStatus.isConnected) return
        if (host.currentState().remoteMachinesByName[cleanNode]?.isSwitching == true) return

        updateNodeSnapshot(cleanNode) { prev -> prev.copy(isSwitching = true, error = null) }
        scope.launch {
            val result =
                withContext(ioDispatcher) {
                    meshGateway.switchRemoteOutbound(
                        nodeName = cleanNode,
                        group = cleanGroup,
                        target = cleanTarget,
                        networkId = networkId,
                    )
                }
            result
                .onSuccess { res ->
                    if (res.switched && res.confirmed) {
                        updateNodeSnapshot(cleanNode) { prev ->
                            prev.copy(isSwitching = false, remoteManageDisabled = false, error = null)
                        }
                        host.showMessage("已切换远端 $cleanNode「$cleanGroup」-> $cleanTarget")
                        loadRemoteSnapshot(cleanNode, networkId)
                    } else {
                        val reason = TsubasaXLogging.redactUri(res.reason.ifBlank { "目标暂不可达" })
                        val notice =
                            if (res.rolledBack) {
                                "远端切换未确认，已自动回滚原出口：$reason"
                            } else {
                                "远端切换未生效，已保持原出口：$reason"
                            }
                        updateNodeSnapshot(cleanNode) { prev ->
                            prev.copy(isSwitching = false, error = notice)
                        }
                        host.showMessage(notice)
                    }
                }.onFailure { err ->
                    handleSwitchFailure(cleanNode, err)
                }
        }
    }

    private fun handleQueryFailure(
        nodeName: String,
        err: Throwable,
    ) {
        if (err is MeshRemoteManageDisabledException) {
            updateNodeSnapshot(nodeName) {
                RemoteMachineSnapshot(isLoading = false, remoteManageDisabled = true)
            }
            return
        }
        val safe = TsubasaXLogging.redactUri(err.message ?: "获取远端状态失败")
        updateNodeSnapshot(nodeName) { prev ->
            prev.copy(isLoading = false, remoteManageDisabled = false, error = safe)
        }
    }

    private fun handleSwitchFailure(
        nodeName: String,
        err: Throwable,
    ) {
        if (err is MeshRemoteManageDisabledException) {
            updateNodeSnapshot(nodeName) {
                RemoteMachineSnapshot(isSwitching = false, remoteManageDisabled = true)
            }
            host.showMessage(MeshRemoteManageDisabledException.DEFAULT_MESSAGE)
            return
        }
        val safe = TsubasaXLogging.redactUri(err.message ?: "远端切换失败")
        updateNodeSnapshot(nodeName) { prev ->
            prev.copy(isSwitching = false, error = safe)
        }
        val msg =
            if (err is MeshRemoteSwitchRolledBackException) {
                "远端切换未确认，对端已触发自动回滚：$safe"
            } else {
                "远端切换失败（若已失联对端将自动回滚）：$safe"
            }
        host.showMessage(msg)
    }

    private fun updateNodeSnapshot(
        nodeName: String,
        transform: (RemoteMachineSnapshot) -> RemoteMachineSnapshot,
    ) {
        host.updateState { cur ->
            val prev = cur.remoteMachinesByName[nodeName] ?: RemoteMachineSnapshot()
            cur.copy(remoteMachinesByName = cur.remoteMachinesByName + (nodeName to transform(prev)))
        }
    }
}
