package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.data.subscription.SubscriptionFetchResult
import io.github.shiyang1026.tsubasax.data.subscription.SubscriptionFetcher
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppCustomGroup
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.SubscriptionProfile
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.VpnRuntimeBridge
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import timber.log.Timber
import java.nio.charset.StandardCharsets
import java.time.Instant
import java.util.UUID

class NodeAndSubscriptionActions(
    private val scope: CoroutineScope,
    private val vpnBridge: VpnRuntimeBridge,
    private val subscriptionFetcher: SubscriptionFetcher,
    private val host: ViewModelActionHost,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    fun saveManualNode(
        node: AppNodeInput,
        originalName: String? = null,
    ) {
        scope.launch {
            val prepared = prepareNodeWithDerivedPsk(node)
            val validated = vpnBridge.ssot.validateNode(prepared).getOrElse { prepared }
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.upsertManualNode(cfg, validated, originalName)
            }
            host.showMessage("已保存节点 ${validated.name}")
        }
    }

    fun deleteManualNode(nodeName: String) {
        scope.launch {
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.deleteManualNode(cfg, nodeName)
            }
            host.showMessage("已删除节点 $nodeName")
        }
    }

    fun importBulkText(rawText: String) {
        val trimmed = rawText.trim()
        if (trimmed.isEmpty()) {
            host.showMessage("导入内容为空")
            return
        }
        scope.launch {
            val parsedResult =
                withContext(ioDispatcher) {
                    if (trimmed.startsWith("tsubasa://", ignoreCase = true) && !trimmed.contains('\n')) {
                        vpnBridge.ssot.parseTsubasaUri(trimmed).map { listOf(it) }
                    } else {
                        vpnBridge.ssot.parseTsubasaSubscription(trimmed.toByteArray(StandardCharsets.UTF_8))
                    }
                }
            parsedResult
                .onSuccess { parsedNodes ->
                    val inputs =
                        parsedNodes.map { parsed ->
                            prepareNodeWithDerivedPsk(parsed.toAppNodeInput())
                        }
                    var addedCount = 0
                    host.mutateConfig(true) { cfg ->
                        val (next, count) = ConfigMutationHelper.addManualNodesDeduplicated(cfg, inputs)
                        addedCount = count
                        next
                    }
                    host.showMessage("成功导入 $addedCount 个节点")
                }.onFailure { err ->
                    val safeErr = TsubasaXLogging.redactUri(err.message ?: "无法解析内容")
                    Timber.tag(LOG_TAG).w("Bulk import failed: %s", safeErr)
                    host.showMessage("导入失败: $safeErr")
                }
        }
    }

    fun requestUriImportConfirmation(rawUri: String) {
        val trimmed = rawUri.trim()
        if (!trimmed.startsWith("tsubasa://", ignoreCase = true)) {
            host.showMessage("不支持的链接协议")
            return
        }
        scope.launch {
            val parsed = withContext(ioDispatcher) { vpnBridge.ssot.parseTsubasaUri(trimmed) }
            host.updateState { state ->
                state.copy(
                    pendingUriImport =
                        PendingUriImport(
                            rawUri = trimmed,
                            parsedNode = parsed.getOrNull(),
                            parseError = parsed.exceptionOrNull()?.message?.let(TsubasaXLogging::redactUri),
                        ),
                )
            }
        }
    }

    fun dismissPendingUriImport() {
        host.updateState { it.copy(pendingUriImport = null) }
    }

    fun confirmPendingUriImport() {
        val pending = host.currentState().pendingUriImport ?: return
        host.updateState { it.copy(pendingUriImport = null) }
        val parsed = pending.parsedNode
        if (parsed == null) {
            host.showMessage("链接解析失败，无法导入")
            return
        }
        scope.launch {
            val input = prepareNodeWithDerivedPsk(parsed.toAppNodeInput())
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.addManualNodesDeduplicated(cfg, listOf(input)).first
            }
            host.showMessage("已导入节点 ${input.name}")
        }
    }

    suspend fun formatNodeShareUri(node: AppNodeInput): Result<String> =
        withContext(ioDispatcher) {
            vpnBridge.ssot.formatNodeUri(node)
        }

    fun saveSubscription(
        name: String,
        url: String,
        cadence: String,
        enabled: Boolean,
        existingId: String? = null,
    ) {
        val cleanName = name.trim()
        val cleanUrl = url.trim()
        if (cleanName.isEmpty() || cleanUrl.isEmpty()) {
            host.showMessage("订阅名称和链接不能为空")
            return
        }
        scope.launch {
            val existing =
                host
                    .currentState()
                    .config.subscriptions
                    .firstOrNull { it.id == existingId }
            val profile =
                existing?.copy(
                    name = cleanName,
                    url = cleanUrl,
                    cadence = cadence,
                    enabled = enabled,
                ) ?: SubscriptionProfile(
                    id = UUID.randomUUID().toString(),
                    name = cleanName,
                    url = cleanUrl,
                    cadence = cadence,
                    enabled = enabled,
                )
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.upsertSubscription(cfg, profile)
            }
            host.showMessage("已保存订阅 $cleanName")
            if (existing == null && enabled) {
                refreshSubscription(profile.id)
            }
        }
    }

    fun deleteSubscription(subscriptionId: String) {
        scope.launch {
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.deleteSubscription(cfg, subscriptionId)
            }
            host.showMessage("已删除订阅")
        }
    }

    fun refreshSubscription(subscriptionId: String) {
        val sub =
            host
                .currentState()
                .config.subscriptions
                .firstOrNull { it.id == subscriptionId } ?: return
        if (subscriptionId in host.currentState().refreshingSubscriptionIds) return
        host.updateState { it.copy(refreshingSubscriptionIds = it.refreshingSubscriptionIds + subscriptionId) }
        scope.launch {
            try {
                val fetchResult = withContext(ioDispatcher) { subscriptionFetcher.fetch(sub.url, sub.etag) }
                applySubscriptionFetchResult(sub, fetchResult)
            } catch (ex: Exception) {
                val safeErr = TsubasaXLogging.redactUri(ex.message ?: "网络请求失败")
                Timber.tag(LOG_TAG).w("Refresh subscription failed: %s", safeErr)
                host.mutateConfig(false) { cfg ->
                    updateSubscriptionById(cfg, subscriptionId) { target -> target.copy(lastError = safeErr) }
                }
                host.showMessage("订阅更新失败: $safeErr")
            } finally {
                host.updateState { it.copy(refreshingSubscriptionIds = it.refreshingSubscriptionIds - subscriptionId) }
            }
        }
    }

    fun selectGroupMember(
        groupTag: String,
        memberTag: String,
    ) {
        scope.launch {
            if (!host.currentState().runtimeStatus.isConnected) {
                host.mutateConfig(false) { cfg ->
                    cfg.copy(selectedMembers = cfg.selectedMembers + (groupTag to memberTag))
                }
                return@launch
            }
            performConnectedSwitch(groupTag = groupTag, memberTag = memberTag, force = false)
        }
    }

    fun confirmPendingForceSwitch() {
        val pending = host.currentState().pendingForceSwitch ?: return
        host.updateState { it.copy(pendingForceSwitch = null) }
        scope.launch {
            if (!host.currentState().runtimeStatus.isConnected) {
                host.mutateConfig(false) { cfg ->
                    cfg.copy(selectedMembers = cfg.selectedMembers + (pending.groupTag to pending.target))
                }
                return@launch
            }
            performConnectedSwitch(groupTag = pending.groupTag, memberTag = pending.target, force = true)
        }
    }

    fun dismissPendingForceSwitch() {
        host.updateState { it.copy(pendingForceSwitch = null) }
    }

    private suspend fun performConnectedSwitch(
        groupTag: String,
        memberTag: String,
        force: Boolean,
    ) {
        vpnBridge.tunnel
            .switchSelectorOutbound(
                groupTag = groupTag,
                outboundTag = memberTag,
                prewarm = true,
                force = force,
            ).onSuccess { result ->
                if (result.switched) {
                    host.mutateConfig(false) { cfg ->
                        cfg.copy(selectedMembers = cfg.selectedMembers + (groupTag to memberTag))
                    }
                    host.updateState { it.copy(pendingForceSwitch = null) }
                    vpnBridge.observability.fetchGroupsSnapshot().onSuccess { snapshot ->
                        host.updateState { it.copy(groupsSnapshot = snapshot) }
                    }
                    if (force) {
                        host.showMessage("已强制切换至 $memberTag")
                    }
                } else if (!force) {
                    val safeReason = TsubasaXLogging.redactUri(result.reason.trim())
                    host.updateState { state ->
                        state.copy(
                            pendingForceSwitch =
                                PendingForceSwitch(
                                    groupTag = groupTag,
                                    previousTarget = result.previous.trim(),
                                    target = memberTag,
                                    reason = safeReason,
                                ),
                        )
                    }
                    host.showMessage("目标节点暂不可达，已保持当前连接")
                } else {
                    host.showMessage("强制切换未生效，已保持当前连接")
                }
            }.onFailure { err ->
                val safeErr = TsubasaXLogging.redactUri(err.message ?: "未知错误")
                host.showMessage("切换出口失败: $safeErr")
            }
    }

    fun saveCustomGroup(
        group: AppCustomGroup,
        originalTag: String? = null,
    ) {
        scope.launch {
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.upsertCustomGroup(cfg, group, originalTag)
            }
            host.showMessage("已保存策略组 ${group.tag}")
        }
    }

    fun deleteCustomGroup(tag: String) {
        scope.launch {
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.deleteCustomGroup(cfg, tag)
            }
            host.showMessage("已删除策略组 $tag")
        }
    }

    fun testLatency(groupTag: String? = null) {
        val state = host.currentState()
        if (state.isTestingLatency) return
        if (!state.hasActiveNodes) {
            host.showMessage("请先添加节点后再测速")
            return
        }
        host.updateState { it.copy(isTestingLatency = true, testingGroupTag = groupTag) }
        scope.launch {
            try {
                val result = runDelayTest(state, groupTag)
                result
                    .onSuccess { delays ->
                        host.updateState { cur -> cur.copy(nodeDelaysMs = cur.nodeDelaysMs + delays) }
                        if (state.runtimeStatus.isConnected) {
                            vpnBridge.observability.fetchGroupsSnapshot().onSuccess { snapshot ->
                                host.updateState { it.copy(groupsSnapshot = snapshot) }
                            }
                        }
                        host.showMessage("测速完成（${delays.size} 项）")
                    }.onFailure { err ->
                        host.showMessage("测速失败: ${err.message ?: "测速引擎不可用"}")
                    }
            } finally {
                host.updateState { it.copy(isTestingLatency = false, testingGroupTag = null) }
            }
        }
    }

    private suspend fun applySubscriptionFetchResult(
        sub: SubscriptionProfile,
        fetchResult: SubscriptionFetchResult,
    ) {
        val nowIso = Instant.now().toString()
        when (fetchResult) {
            is SubscriptionFetchResult.NotModified -> {
                host.mutateConfig(false) { cfg ->
                    updateSubscriptionById(cfg, sub.id) { target ->
                        target.copy(
                            etag = fetchResult.etag ?: target.etag,
                            userinfo = fetchResult.userinfo ?: target.userinfo,
                            lastUpdatedAt = nowIso,
                            lastError = null,
                        )
                    }
                }
                host.showMessage("订阅 ${sub.name} 已是最新（304）")
            }

            is SubscriptionFetchResult.Updated -> {
                val parsedNodes =
                    withContext(ioDispatcher) {
                        vpnBridge.ssot.parseTsubasaSubscription(fetchResult.body)
                    }.getOrThrow()
                val derived = parsedNodes.map { prepareNodeWithDerivedPsk(it.toAppNodeInput()) }
                host.mutateConfig(true) { cfg ->
                    updateSubscriptionById(cfg, sub.id) { target ->
                        target.copy(
                            etag = fetchResult.etag,
                            userinfo = fetchResult.userinfo ?: target.userinfo,
                            lastUpdatedAt = nowIso,
                            lastError = null,
                            nodes = derived,
                        )
                    }
                }
                host.showMessage("已更新订阅 ${sub.name}（${derived.size} 个节点）")
            }
        }
    }

    private suspend fun runDelayTest(
        state: MainUiState,
        groupTag: String?,
    ): Result<Map<String, Int>> =
        withContext(ioDispatcher) {
            if (state.runtimeStatus.isConnected) {
                val targetGroup = groupTag ?: TsubasaConstants.GROUP_DEFAULT
                val testUrl = state.config.urlTestUrl.ifBlank { TsubasaConstants.DEFAULT_URL_TEST }
                vpnBridge.tunnel.urlTestGroup(targetGroup, testUrl)
            } else {
                val targets = if (groupTag == null) emptyList() else resolveGroupTargetNodes(state, groupTag)
                vpnBridge.ssot.offlineProbeDelays(state.config, targets)
            }
        }

    private suspend fun prepareNodeWithDerivedPsk(node: AppNodeInput): AppNodeInput =
        withContext(ioDispatcher) {
            var next = node
            val password = next.password?.trim().orEmpty()
            if (password.isNotEmpty() && next.psk.isNullOrBlank()) {
                vpnBridge.ssot.derivePsk(password).onSuccess { derived ->
                    if (derived.isNotBlank()) {
                        next = next.copy(psk = derived)
                    }
                }
            }
            val viaPassword = next.viaPassword?.trim().orEmpty()
            if (viaPassword.isNotEmpty() && next.viaPsk.isNullOrBlank()) {
                vpnBridge.ssot.derivePsk(viaPassword).onSuccess { derived ->
                    if (derived.isNotBlank()) {
                        next = next.copy(viaPsk = derived)
                    }
                }
            }
            next
        }

    private fun updateSubscriptionById(
        config: AppConfig,
        subscriptionId: String,
        transform: (SubscriptionProfile) -> SubscriptionProfile,
    ): AppConfig =
        config.copy(
            subscriptions =
                config.subscriptions.map { item ->
                    if (item.id == subscriptionId) transform(item) else item
                },
        )

    private fun resolveGroupTargetNodes(
        state: MainUiState,
        groupTag: String,
    ): List<String> {
        val activeNodeNames =
            state.config
                .allActiveNodes()
                .map { it.name }
                .toSet()
        val custom = state.config.customGroups.firstOrNull { it.tag == groupTag }
        if (custom != null) {
            return custom.outbounds.filter { it in activeNodeNames }
        }
        return emptyList()
    }

    companion object {
        private const val LOG_TAG = "NodeSubActions"
    }
}
