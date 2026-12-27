package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.vpn.VpnObservabilityGateway
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.launch
import timber.log.Timber

class ConnectionGroupActions(
    private val scope: CoroutineScope,
    private val observability: VpnObservabilityGateway,
    private val host: ViewModelActionHost,
) {
    fun closeGroup(
        groupLabel: String,
        connectionIds: List<String>,
    ) {
        val uniqueIds = connectionIds.map { it.trim() }.filter { it.isNotEmpty() }.distinct()
        if (uniqueIds.isEmpty()) {
            host.showMessage("该分组下暂无可断开的活跃连接")
            return
        }
        val label = groupLabel.trim().ifEmpty { "当前分组" }
        scope.launch {
            var closedCount = 0
            var failedCount = 0
            for (connectionId in uniqueIds) {
                observability
                    .closeConnection(connectionId)
                    .onSuccess { closedCount += 1 }
                    .onFailure { failedCount += 1 }
            }
            observability.fetchConnectionsSnapshot().onSuccess { snap ->
                host.updateState { it.copy(connectionsSnapshot = snap) }
            }
            Timber.tag(LOG_TAG).i(
                "event=connections_group_closed group=%s requested=%d closed=%d failed=%d",
                TsubasaXLogging.redactUri(label),
                uniqueIds.size,
                closedCount,
                failedCount,
            )
            when {
                failedCount == 0 -> host.showMessage("已断开 $label 的 $closedCount 条连接")
                closedCount > 0 -> host.showMessage("已断开 $label 的 $closedCount/${uniqueIds.size} 条连接")
                else -> host.showMessage("断开 $label 连接失败")
            }
        }
    }

    companion object {
        private const val LOG_TAG = "ConnectionGroupActions"
    }
}
