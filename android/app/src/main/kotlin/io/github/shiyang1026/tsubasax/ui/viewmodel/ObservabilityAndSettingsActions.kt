package io.github.shiyang1026.tsubasax.ui.viewmodel

import android.os.Build
import android.os.Debug
import io.github.shiyang1026.tsubasax.AppContainer
import io.github.shiyang1026.tsubasax.BuildConfig
import io.github.shiyang1026.tsubasax.data.diagnostics.DiagnosticExportResult
import io.github.shiyang1026.tsubasax.data.diagnostics.DiagnosticMetadata
import io.github.shiyang1026.tsubasax.logging.RollingFileLogStore
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppCustomRuleSet
import io.github.shiyang1026.tsubasax.model.AppDnsInput
import io.github.shiyang1026.tsubasax.model.AppProtocolOptions
import io.github.shiyang1026.tsubasax.model.ConnectionRuleMatcher
import io.github.shiyang1026.tsubasax.model.PerAppProxyMode
import io.github.shiyang1026.tsubasax.model.StoredUserRule
import io.github.shiyang1026.tsubasax.vpn.VpnStoragePaths
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.io.File
import java.time.Instant

interface ViewModelActionHost {
    fun currentState(): MainUiState

    fun updateState(transform: (MainUiState) -> MainUiState)

    suspend fun mutateConfig(
        reloadIfConnected: Boolean,
        transform: (AppConfig) -> AppConfig,
    ): AppConfig

    suspend fun clearAllConfig()

    fun showMessage(message: String)
}

class ObservabilityAndSettingsActions(
    private val scope: CoroutineScope,
    private val container: AppContainer,
    private val host: ViewModelActionHost,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    private val bridge get() = container.vpnBridge
    private val selfPackageName get() = container.appContext.packageName

    val connectionGroups: ConnectionGroupActions =
        ConnectionGroupActions(
            scope = scope,
            observability = container.vpnBridge.observability,
            host = host,
        )

    fun closeConnection(connectionId: String) {
        scope.launch {
            bridge.observability
                .closeConnection(connectionId)
                .onSuccess {
                    bridge.observability.fetchConnectionsSnapshot().onSuccess { snap ->
                        host.updateState { it.copy(connectionsSnapshot = snap) }
                    }
                    host.showMessage("已断开连接")
                }.onFailure { err ->
                    host.showMessage("断开连接失败: ${err.message ?: "未知错误"}")
                }
        }
    }

    fun closeAllConnections() {
        scope.launch {
            bridge.observability
                .closeAllConnections()
                .onSuccess {
                    bridge.observability.fetchConnectionsSnapshot().onSuccess { snap ->
                        host.updateState { it.copy(connectionsSnapshot = snap) }
                    }
                    host.showMessage("已断开全部活跃连接")
                }.onFailure { err ->
                    host.showMessage("断开全部连接失败: ${err.message ?: "未知错误"}")
                }
        }
    }

    fun addQuickDomainRule(
        domain: String,
        outbound: String,
        reject: Boolean,
        closeMatchingExisting: Boolean,
    ) {
        val cleanDomain = domain.trim().removePrefix(".")
        if (cleanDomain.isEmpty()) {
            host.showMessage("目标域名不能为空")
            return
        }
        scope.launch {
            val stored = ConfigMutationHelper.createDomainRule(cleanDomain, outbound, reject)
            host.mutateConfig(true) { cfg -> ConfigMutationHelper.upsertUserRule(cfg, stored) }
            if (closeMatchingExisting && host.currentState().runtimeStatus.isConnected) {
                val matcher =
                    ConnectionRuleMatcher(
                        kind = "DOMAIN-SUFFIX",
                        pattern = cleanDomain,
                    )
                bridge.observability.closeMatchingConnections(matcher).onSuccess { res ->
                    host.showMessage("已新建规则并切断 ${res.closed} 条匹配连接")
                }
            } else {
                host.showMessage("已为 $cleanDomain 新建规则")
            }
        }
    }

    fun tryRule(
        domain: String,
        ip: String,
        network: String,
        port: Int,
    ) {
        if (!host.currentState().runtimeStatus.isConnected) {
            host.showMessage("请先连接隧道后再执行规则试算")
            return
        }
        host.updateState { it.copy(isTryingRule = true) }
        scope.launch {
            try {
                bridge.observability
                    .tryRule(domain.trim(), ip.trim(), network.trim().ifEmpty { "tcp" }, port.coerceIn(0, 65535))
                    .onSuccess { res -> host.updateState { it.copy(ruleTryResult = res) } }
                    .onFailure { err -> host.showMessage("规则试算失败: ${err.message ?: "未知错误"}") }
            } finally {
                host.updateState { it.copy(isTryingRule = false) }
            }
        }
    }

    fun toggleLogsPaused() {
        host.updateState { it.copy(logsPaused = !it.logsPaused) }
    }

    fun clearLogs() {
        scope.launch(ioDispatcher) {
            container.rollingFileLogStore.clear()
            bridge.observability.clearVpnLogs()
            host.updateState { it.copy(logEntries = emptyList()) }
            host.showMessage("已清空本地日志")
        }
    }

    suspend fun exportDiagnosticBundle(): Result<DiagnosticExportResult> =
        withContext(ioDispatcher) {
            runCatching {
                val memInfo = Debug.MemoryInfo()
                Debug.getMemoryInfo(memInfo)
                val pssBytes = memInfo.totalPss.toLong() * 1024L
                val metadata =
                    DiagnosticMetadata(
                        exportedAt = Instant.now().toString(),
                        appVersion = BuildConfig.VERSION_NAME,
                        androidSdkInt = Build.VERSION.SDK_INT,
                        deviceModel = "${Build.MANUFACTURER} ${Build.MODEL}",
                        supportedAbis = Build.SUPPORTED_ABIS.toList(),
                        pssBytes = pssBytes,
                        logTotalBytes = container.rollingFileLogStore.totalSizeBytes(),
                        rulesetTotalBytes = container.rulesetStorageManager.totalSizeBytes(),
                    )
                val vpnLogStore = RollingFileLogStore(VpnStoragePaths.vpnLogDir(container.appContext))
                val vpnRecentLogs = vpnLogStore.readRecentLines(MAX_VPN_LOG_LINES_FOR_BUNDLE)
                val extraFiles =
                    if (vpnRecentLogs.isNotEmpty()) {
                        mapOf("vpn-process.log" to vpnRecentLogs.joinToString("\n"))
                    } else {
                        emptyMap()
                    }
                val fileName = "tsubasax-diagnostics-${System.currentTimeMillis()}.zip"
                val outFile = File(container.diagnosticsDir(), fileName)
                container.diagnosticExporter.exportBundle(
                    outputFile = outFile,
                    config = host.currentState().config,
                    metadata = metadata,
                    logStore = container.rollingFileLogStore,
                    extraTextFiles = extraFiles,
                )
            }
        }

    fun saveUserRule(storedRule: StoredUserRule) {
        scope.launch {
            host.mutateConfig(true) { cfg -> ConfigMutationHelper.upsertUserRule(cfg, storedRule) }
            host.showMessage("已保存自定义规则")
        }
    }

    fun deleteUserRule(ruleId: String) {
        scope.launch {
            host.mutateConfig(true) { cfg -> ConfigMutationHelper.deleteUserRule(cfg, ruleId) }
            host.showMessage("已删除自定义规则")
        }
    }

    fun moveUserRule(
        ruleId: String,
        delta: Int,
    ) {
        scope.launch {
            host.mutateConfig(true) { cfg -> ConfigMutationHelper.moveUserRule(cfg, ruleId, delta) }
        }
    }

    fun toggleUserRule(
        ruleId: String,
        enabled: Boolean,
    ) {
        scope.launch {
            host.mutateConfig(true) { cfg -> ConfigMutationHelper.toggleUserRuleEnabled(cfg, ruleId, enabled) }
        }
    }

    fun saveCustomRuleSet(
        ruleSet: AppCustomRuleSet,
        originalTag: String? = null,
    ) {
        scope.launch {
            host.mutateConfig(true) { cfg -> ConfigMutationHelper.upsertCustomRuleSet(cfg, ruleSet, originalTag) }
            host.showMessage("已保存规则集 ${ruleSet.tag}")
        }
    }

    fun deleteCustomRuleSet(tag: String) {
        scope.launch {
            host.mutateConfig(true) { cfg -> ConfigMutationHelper.deleteCustomRuleSet(cfg, tag) }
            withContext(ioDispatcher) {
                container.rulesetStorageManager.deleteCustom(tag)
                bridge.ssot.deleteCustomRuleset(tag)
            }
            refreshRulesetStatus()
            host.showMessage("已删除规则集 $tag")
        }
    }

    fun refreshRulesetStatus() {
        scope.launch {
            withContext(ioDispatcher) { bridge.ssot.ensureBaselineRulesets() }
                .onSuccess { status -> host.updateState { it.copy(rulesetRecords = status.rulesets) } }
        }
    }

    fun syncRulesets(tags: List<String> = emptyList()) {
        if (host.currentState().isSyncingRulesets) return
        host.updateState { it.copy(isSyncingRulesets = true) }
        scope.launch {
            try {
                val res = withContext(ioDispatcher) { bridge.ssot.syncRulesets(host.currentState().config, tags) }
                res
                    .onSuccess { syncRes ->
                        host.updateState { it.copy(rulesetRecords = syncRes.rulesets) }
                        container.rulesetStorageManager.enforceQuota()
                        val errCount = syncRes.errors.size
                        host.showMessage(
                            if (errCount == 0) "规则集同步完成" else "规则集同步完成，$errCount 项失败",
                        )
                    }.onFailure { err ->
                        host.showMessage("规则集同步失败: ${err.message ?: "未知错误"}")
                    }
            } finally {
                host.updateState { it.copy(isSyncingRulesets = false) }
            }
        }
    }

    fun updateNetworkDnsAndProtocol(
        dns: AppDnsInput,
        conservativeMtu: Boolean,
        tunMtu: Int,
        protocolDefaults: AppProtocolOptions?,
    ) {
        scope.launch {
            host.mutateConfig(true) { cfg ->
                cfg.copy(
                    dns = dns,
                    conservativeMtu = conservativeMtu,
                    tunMtu = tunMtu,
                    protocolDefaults = protocolDefaults,
                )
            }
            host.showMessage("已保存网络、DNS 与协议配置")
        }
    }

    fun loadInstalledApps() {
        if (host.currentState().isLoadingApps) return
        host.updateState { it.copy(isLoadingApps = true) }
        scope.launch {
            try {
                val apps = container.installedAppRepository.loadInstalledApps()
                host.updateState { it.copy(installedApps = apps) }
            } finally {
                host.updateState { it.copy(isLoadingApps = false) }
            }
        }
    }

    fun setPerAppMode(mode: PerAppProxyMode) {
        scope.launch {
            host.mutateConfig(true) { cfg -> ConfigMutationHelper.setPerAppMode(cfg, mode) }
        }
    }

    fun togglePerAppPackage(packageName: String) {
        scope.launch {
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.togglePerAppPackage(cfg, packageName, selfPackageName)
            }
        }
    }

    suspend fun exportBackupJson(includeCredentials: Boolean): Result<String> =
        withContext(ioDispatcher) {
            bridge.ssot.exportConfigBackupJson(
                config = host.currentState().config,
                includeCredentials = includeCredentials,
                appVersion = BuildConfig.VERSION_NAME,
            )
        }

    fun validateBackupImportJson(rawJson: String) {
        scope.launch {
            val res = withContext(ioDispatcher) { bridge.ssot.validateConfigBackupJson(rawJson) }
            res
                .onSuccess { validation ->
                    if (!validation.valid) {
                        host.showMessage("备份文件校验未通过")
                    } else {
                        host.updateState {
                            it.copy(pendingBackupImport = PendingBackupImport(rawJson, validation))
                        }
                    }
                }.onFailure { err ->
                    host.showMessage("备份文件解析失败: ${err.message ?: "格式错误"}")
                }
        }
    }

    fun resolvePendingBackupImport(confirm: Boolean) {
        val pending = host.currentState().pendingBackupImport ?: return
        host.updateState { it.copy(pendingBackupImport = null) }
        if (!confirm) return
        scope.launch {
            host.mutateConfig(true) { cfg ->
                ConfigMutationHelper.applyValidatedBackup(cfg, pending.validation.backup)
            }
            host.showMessage("已恢复备份配置")
        }
    }

    fun repairTunnel() {
        scope.launch {
            bridge.tunnel.stopVpn()
            val cfg = host.currentState().config
            if (cfg.hasActiveNodesOrMesh()) {
                bridge.tunnel
                    .startVpn(cfg)
                    .onSuccess { host.showMessage("已重新建立隧道") }
                    .onFailure { err -> host.showMessage("隧道重建失败: ${err.message ?: "未知错误"}") }
            } else {
                host.showMessage("已清理隧道状态")
            }
        }
    }

    fun clearCacheAndReset(resetConfig: Boolean) {
        scope.launch {
            withContext(ioDispatcher) {
                container.installedAppRepository.clearIconCache()
                container.rollingFileLogStore.clear()
                container.rulesetStorageManager.enforceQuota()
            }
            if (resetConfig) {
                bridge.tunnel.stopVpn()
                host.clearAllConfig()
                host.showMessage("已重置全部配置并清空缓存")
            } else {
                host.showMessage("已清空日志与图标缓存")
            }
        }
    }

    companion object {
        private const val MAX_VPN_LOG_LINES_FOR_BUNDLE = 2000
    }
}
