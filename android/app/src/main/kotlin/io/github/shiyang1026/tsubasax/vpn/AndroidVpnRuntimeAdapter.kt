package io.github.shiyang1026.tsubasax.vpn

import android.content.Context
import io.github.shiyang1026.tsubasax.logging.RollingFileLogStore
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.AppProfileRequestBuilder
import io.github.shiyang1026.tsubasax.model.AppProfileResponse
import io.github.shiyang1026.tsubasax.model.BackupValidationResult
import io.github.shiyang1026.tsubasax.model.CloseConnectionsResult
import io.github.shiyang1026.tsubasax.model.ConnectionRuleMatcher
import io.github.shiyang1026.tsubasax.model.ConnectionsSnapshot
import io.github.shiyang1026.tsubasax.model.CustomSourceInput
import io.github.shiyang1026.tsubasax.model.DnsDecisionsSnapshot
import io.github.shiyang1026.tsubasax.model.ExportBackupRequest
import io.github.shiyang1026.tsubasax.model.GroupsSnapshot
import io.github.shiyang1026.tsubasax.model.ProfileBuildContext
import io.github.shiyang1026.tsubasax.model.RuleTryResult
import io.github.shiyang1026.tsubasax.model.RulesetStatusResponse
import io.github.shiyang1026.tsubasax.model.RulesetSyncRequest
import io.github.shiyang1026.tsubasax.model.RulesetSyncResponse
import io.github.shiyang1026.tsubasax.model.SelectorSwitchResult
import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaFormatUriResponse
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import io.github.shiyang1026.tsubasax.model.TsubasaParsedNode
import io.github.shiyang1026.tsubasax.model.TsubasaSubscriptionNodesResponse
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeProvider
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreRuntimeBridge
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreSsotBridge
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.flow.SharingStarted
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.map
import kotlinx.coroutines.flow.stateIn
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import timber.log.Timber
import java.io.File
import java.time.Instant

object AndroidVpnBridgeFactory {
    fun create(
        context: Context,
        rulesetDir: File,
        scope: CoroutineScope,
    ): VpnRuntimeBridge {
        val appContext = context.applicationContext
        val vpnClient = TsubasaVpnClient(appContext)
        val runtimeBridge = CoreBridgeProvider.runtimeBridge()
        val ssotBridge = CoreBridgeProvider.ssotBridge()
        val offlineProber = OfflineDelayProber.create(appContext)
        val ssotGateway =
            AndroidCoreSsotGateway(
                appContext = appContext,
                rulesetDir = rulesetDir,
                runtimeBridge = runtimeBridge,
                ssotBridge = ssotBridge,
                offlineProber = offlineProber,
            )
        val tunnelGateway =
            AndroidVpnTunnelGateway(
                vpnClient = vpnClient,
                runtimeBridge = runtimeBridge,
                ssotGateway = ssotGateway,
                scope = scope,
            )
        val observabilityGateway =
            AndroidVpnObservabilityGateway(
                appContext = appContext,
                vpnClient = vpnClient,
            )
        val meshGateway =
            MeshControlClient(
                invokeRoute = { method, pathAndQuery, bodyJson ->
                    vpnClient.invokeControlRoute(method, pathAndQuery, bodyJson)
                },
            )
        return VpnRuntimeBridge(
            tunnel = tunnelGateway,
            observability = observabilityGateway,
            ssot = ssotGateway,
            mesh = meshGateway,
        )
    }
}

private class AndroidVpnTunnelGateway(
    private val vpnClient: TsubasaVpnClient,
    private val runtimeBridge: CoreRuntimeBridge,
    private val ssotGateway: CoreSsotGateway,
    scope: CoroutineScope,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : VpnTunnelGateway {
    private val selectorSwitchClient =
        SelectorSwitchClient(
            invokeRoute = { method, pathAndQuery, bodyJson ->
                vpnClient.invokeControlRoute(method, pathAndQuery, bodyJson)
            },
            legacySelectOutbound = { groupTag, outboundTag ->
                vpnClient.selectOutbound(groupTag, outboundTag)
            },
            ioDispatcher = ioDispatcher,
        )

    override val runtimeStatus: StateFlow<VpnRuntimeStatus> =
        vpnClient.snapshot
            .map { snap -> snap.toRuntimeStatus() }
            .stateIn(
                scope = scope,
                started = SharingStarted.Eagerly,
                initialValue = vpnClient.snapshot.value.toRuntimeStatus(),
            )

    override fun bind() {
        vpnClient.bind()
    }

    override fun unbind() {
        vpnClient.unbind()
    }

    override suspend fun startVpn(config: AppConfig): Result<Unit> =
        withContext(ioDispatcher) {
            runCatching {
                val built = ssotGateway.buildCoreProfile(config).getOrThrow()
                if (built.configJson.isBlank()) {
                    error("核心配置生成为空")
                }
                val activeNode =
                    if (config.isMeshOnlyMode()) {
                        TsubasaConstants.MESH_ONLY_NODE_LABEL
                    } else {
                        config.selectedMembers[TsubasaConstants.GROUP_DEFAULT]
                            ?: config
                                .allActiveNodes()
                                .firstOrNull()
                                ?.name
                                .orEmpty()
                    }
                vpnClient.startTunnel(
                    configJson = built.configJson,
                    activeNodeName = activeNode,
                    outboundMode = config.outboundMode,
                    allowLan = false,
                )
            }
        }

    override suspend fun stopVpn(): Result<Unit> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.stopTunnel() }
        }

    override suspend fun reloadVpn(config: AppConfig): Result<Unit> = startVpn(config)

    override suspend fun setOutboundMode(mode: String): Result<Unit> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.setOutboundMode(mode) }
        }

    override suspend fun selectOutbound(
        groupTag: String,
        outboundTag: String,
    ): Result<Unit> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.selectOutbound(groupTag, outboundTag) }
        }

    override suspend fun switchSelectorOutbound(
        groupTag: String,
        outboundTag: String,
        prewarm: Boolean,
        force: Boolean,
        timeoutMs: Int,
    ): Result<SelectorSwitchResult> =
        selectorSwitchClient.switchOutbound(
            groupTag = groupTag,
            outboundTag = outboundTag,
            prewarm = prewarm,
            force = force,
            timeoutMs = timeoutMs,
        )

    override suspend fun urlTestGroup(
        groupTag: String,
        testUrl: String,
        timeoutMs: Int,
    ): Result<Map<String, Int>> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.urlTestGroup(groupTag, testUrl, timeoutMs) }
        }

    override suspend fun onTrimMemory(level: Int) {
        if (!CoreBridgeProvider.isMainProcessSetupDone()) return
        withContext(ioDispatcher) {
            if (VpnMemoryPressureMapper.toCorePressureLevel(level) != null) {
                runtimeBridge.freeOSMemory()
            }
        }
    }
}

private class AndroidVpnObservabilityGateway(
    private val appContext: Context,
    private val vpnClient: TsubasaVpnClient,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : VpnObservabilityGateway {
    override suspend fun fetchStatusSnapshot(): Result<StatusSnapshot> =
        withContext(ioDispatcher) {
            runCatching {
                vpnClient.fetchStatusSnapshot()
                    ?: vpnClient.snapshot.value.statusSnapshot
                    ?: error("暂无状态快照")
            }
        }

    override suspend fun fetchGroupsSnapshot(): Result<GroupsSnapshot> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.fetchGroupsSnapshot() }
        }

    override suspend fun fetchConnectionsSnapshot(limit: Int): Result<ConnectionsSnapshot> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.fetchConnectionsSnapshot(limit) }
        }

    override suspend fun closeConnection(connectionId: String): Result<Unit> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.closeConnection(connectionId) }
        }

    override suspend fun closeAllConnections(): Result<Unit> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.closeAllConnections() }
        }

    override suspend fun closeMatchingConnections(matcher: ConnectionRuleMatcher): Result<CloseConnectionsResult> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.closeMatchingConnections(matcher) }
        }

    override suspend fun tryRule(
        domain: String,
        ip: String,
        network: String,
        port: Int,
    ): Result<RuleTryResult> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.tryRule(domain = domain, ip = ip, network = network, port = port) }
        }

    override suspend fun fetchDnsDecisions(limit: Int): Result<DnsDecisionsSnapshot> =
        withContext(ioDispatcher) {
            runCatching { vpnClient.fetchDnsDecisions(limit) }
        }

    override suspend fun fetchRecentVpnLogs(limit: Int): Result<List<TsubasaXLogEntry>> =
        withContext(ioDispatcher) {
            runCatching {
                val ipcLogs =
                    if (vpnClient.snapshot.value.serviceBound) {
                        runCatching { vpnClient.fetchRecentLogs(limit) }.getOrNull()
                    } else {
                        null
                    }
                if (!ipcLogs.isNullOrEmpty()) {
                    ipcLogs
                } else {
                    val store = RollingFileLogStore(VpnStoragePaths.vpnLogDir(appContext))
                    store.readRecentLines(limit).mapNotNull(::parseRollingLogLine)
                }
            }
        }

    override suspend fun clearVpnLogs(): Result<Unit> =
        withContext(ioDispatcher) {
            runCatching {
                if (vpnClient.snapshot.value.serviceBound) {
                    runCatching { vpnClient.clearVpnLogs() }
                }
                RollingFileLogStore(VpnStoragePaths.vpnLogDir(appContext)).clear()
            }
        }
}

private class AndroidCoreSsotGateway(
    private val appContext: Context,
    private val rulesetDir: File,
    private val runtimeBridge: CoreRuntimeBridge,
    private val ssotBridge: CoreSsotBridge,
    private val offlineProber: OfflineDelayProber,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) : CoreSsotGateway {
    override suspend fun offlineProbeDelays(
        config: AppConfig,
        targetNodes: List<String>,
    ): Result<Map<String, Int>> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                try {
                    offlineProber.probeNodes(config = config, targetNodes = targetNodes)
                } finally {
                    runtimeBridge.freeOSMemory()
                }
            }
        }

    override suspend fun parseTsubasaUri(uri: String): Result<TsubasaParsedNode> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                val raw = ssotBridge.parseTsubasaUriJson(uri)
                val parsed = TsubasaJson.codec.decodeFromString<TsubasaParsedNode>(raw)
                if (!parsed.ip.isNullOrBlank()) {
                    Timber.tag(LOG_TAG).i(
                        "event=uri_parsed_with_ip node=%s has_ip=true",
                        parsed.name,
                    )
                }
                parsed
            }.onFailure { err ->
                Timber.tag(LOG_TAG).w(
                    "event=uri_parse_failed err=%s",
                    TsubasaXLogging.redactUri(err.message ?: "unknown"),
                )
            }
        }

    override suspend fun parseTsubasaSubscription(rawBody: ByteArray): Result<List<TsubasaParsedNode>> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                try {
                    val raw = ssotBridge.parseTsubasaSubscriptionJson(rawBody)
                    val nodes = TsubasaJson.codec.decodeFromString<TsubasaSubscriptionNodesResponse>(raw).nodes
                    Timber.tag(LOG_TAG).i("event=subscription_parsed node_count=%d", nodes.size)
                    nodes
                } finally {
                    runtimeBridge.freeOSMemory()
                }
            }.onFailure { err ->
                Timber.tag(LOG_TAG).w(
                    "event=subscription_parse_failed err=%s",
                    TsubasaXLogging.redactUri(err.message ?: "unknown"),
                )
            }
        }

    override suspend fun validateNode(node: AppNodeInput): Result<AppNodeInput> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                val req = TsubasaJson.codec.encodeToString(node.toTsubasaParsedNode())
                val out = ssotBridge.validateTsubasaNodeJson(req)
                if (out.isBlank()) {
                    node
                } else {
                    val normalized = TsubasaJson.codec.decodeFromString<TsubasaParsedNode>(out)
                    node.mergeValidatedNode(normalized)
                }
            }
        }

    override suspend fun formatNodeUri(node: AppNodeInput): Result<String> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                val req = TsubasaJson.codec.encodeToString(node.toTsubasaParsedNode())
                val out = ssotBridge.formatTsubasaUriJson(req)
                TsubasaJson.codec.decodeFromString<TsubasaFormatUriResponse>(out).uri
            }
        }

    override suspend fun derivePsk(password: String): Result<String> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                try {
                    ssotBridge.deriveTsubasaPsk(password)
                } finally {
                    runtimeBridge.freeOSMemory()
                }
            }
        }

    override suspend fun buildCoreProfile(config: AppConfig): Result<AppProfileResponse> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                try {
                    ensureBaselineRulesetsPresentIfNeeded()
                    val workDir = VpnStoragePaths.coreWorkingDir(appContext).apply { mkdirs() }
                    val meshDir =
                        if (config.mesh.enabled) {
                            VpnStoragePaths.meshStateDir(appContext).absolutePath
                        } else {
                            null
                        }
                    val ctx =
                        ProfileBuildContext(
                            selfPackageName = appContext.packageName,
                            cacheFilePath = File(workDir, "cache.db").absolutePath,
                            rulesetDir = rulesetDir.absolutePath,
                            meshStateDir = meshDir,
                        )
                    val reqJson = AppProfileRequestBuilder.buildProfileRequestJson(config, ctx)
                    val respJson = ssotBridge.buildCoreProfileJson(reqJson)
                    val resp = TsubasaJson.codec.decodeFromString<AppProfileResponse>(respJson)
                    Timber.tag(LOG_TAG).i(
                        "event=core_profile_built mesh_enabled=%s mesh_only=%s exits=%d has_autotune=%s",
                        config.mesh.enabled,
                        config.isMeshOnlyMode(),
                        config.mesh.exits.count { it.isEffectivelyEnabled() },
                        !config.protocolDefaults?.autotune.isNullOrBlank(),
                    )
                    resp
                } finally {
                    runtimeBridge.freeOSMemory()
                }
            }.onFailure { err ->
                Timber.tag(LOG_TAG).w(
                    "event=core_profile_build_failed err=%s",
                    TsubasaXLogging.redactUri(err.message ?: "unknown"),
                )
            }
        }

    override suspend fun exportConfigBackupJson(
        config: AppConfig,
        includeCredentials: Boolean,
        appVersion: String,
    ): Result<String> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                try {
                    val mode =
                        if (includeCredentials) {
                            TsubasaConstants.BACKUP_EXPORT_MODE_WITH_CREDENTIALS
                        } else {
                            TsubasaConstants.BACKUP_EXPORT_MODE_REDACTED
                        }
                    val backup =
                        config.toConfigBackup(
                            exportedAt = Instant.now().toString(),
                            appVersion = appVersion,
                            redacted = !includeCredentials,
                        )
                    val reqJson = TsubasaJson.codec.encodeToString(ExportBackupRequest(mode = mode, backup = backup))
                    ssotBridge.exportConfigBackupJson(reqJson)
                } finally {
                    runtimeBridge.freeOSMemory()
                }
            }
        }

    override suspend fun validateConfigBackupJson(rawJson: String): Result<BackupValidationResult> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                try {
                    val out = ssotBridge.validateConfigBackupJson(rawJson)
                    TsubasaJson.codec.decodeFromString<BackupValidationResult>(out)
                } finally {
                    runtimeBridge.freeOSMemory()
                }
            }
        }

    override suspend fun ensureBaselineRulesets(): Result<RulesetStatusResponse> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                try {
                    rulesetDir.mkdirs()
                    val out = ssotBridge.ensureBaselineRulesets(rulesetDir.absolutePath)
                    TsubasaJson.codec.decodeFromString<RulesetStatusResponse>(out)
                } finally {
                    runtimeBridge.freeOSMemory()
                }
            }
        }

    override suspend fun syncRulesets(
        config: AppConfig,
        tags: List<String>,
    ): Result<RulesetSyncResponse> =
        withContext(ioDispatcher) {
            runCatching {
                ensureMainProcessLowMemorySetup()
                try {
                    rulesetDir.mkdirs()
                    val customSources =
                        config.customRuleSets.map { rs ->
                            CustomSourceInput(tag = rs.tag, url = rs.url, format = rs.format)
                        }
                    val req =
                        RulesetSyncRequest(
                            dir = rulesetDir.absolutePath,
                            includeBuiltin = true,
                            customSources = customSources,
                            tags = tags,
                        )
                    val out = ssotBridge.syncRulesetsJson(TsubasaJson.codec.encodeToString(req))
                    TsubasaJson.codec.decodeFromString<RulesetSyncResponse>(out)
                } finally {
                    runtimeBridge.freeOSMemory()
                }
            }
        }

    override suspend fun deleteCustomRuleset(tag: String): Result<Unit> =
        withContext(ioDispatcher) {
            runCatching { ssotBridge.deleteCustomRuleset(rulesetDir.absolutePath, tag) }
        }

    private fun ensureMainProcessLowMemorySetup() {
        CoreBridgeProvider.ensureMainProcessLowMemorySetup(appContext)
    }

    private fun ensureBaselineRulesetsPresentIfNeeded() {
        rulesetDir.mkdirs()
        if (hasAllBaselineRulesets(rulesetDir)) return
        try {
            ssotBridge.ensureBaselineRulesets(rulesetDir.absolutePath)
            Timber.tag(LOG_TAG).i("Initialized baseline .srs rulesets in %s", rulesetDir.name)
        } catch (ex: Exception) {
            Timber.tag(LOG_TAG).w("Failed to initialize baseline rulesets before connect: %s", ex.message)
        }
    }

    companion object {
        private const val LOG_TAG = "AndroidCoreSsot"
    }
}

internal fun hasAllBaselineRulesets(rulesetDir: File): Boolean =
    TsubasaConstants.BUILTIN_RULESET_TAGS.all { tag ->
        val file = File(rulesetDir, "$tag.srs")
        file.isFile && file.length() > 0L
    }

internal fun parseRollingLogLine(rawLine: String): TsubasaXLogEntry? {
    val line = rawLine.trim()
    if (line.isEmpty()) return null
    val openBracket = line.indexOf(" [")
    val closeBracket = if (openBracket > 0) line.indexOf("] ", openBracket + 2) else -1
    if (openBracket <= 0 || closeBracket <= openBracket) {
        return TsubasaXLogEntry(timestamp = "", level = "INFO", tag = "vpn", message = line)
    }
    val timestamp = line.substring(0, openBracket).trim()
    val level = line.substring(openBracket + 2, closeBracket).trim().ifEmpty { "INFO" }
    val rest = line.substring(closeBracket + 2)
    val colonIdx = rest.indexOf(": ")
    val tag = if (colonIdx > 0) rest.substring(0, colonIdx).trim() else "vpn"
    val message = if (colonIdx > 0) rest.substring(colonIdx + 2) else rest
    return TsubasaXLogEntry(timestamp = timestamp, level = level, tag = tag, message = message)
}

internal fun AppNodeInput.toTsubasaParsedNode(): TsubasaParsedNode =
    TsubasaParsedNode(
        name = name.trim(),
        server = server.trim(),
        password = password.orEmpty().trim(),
        transport = transport?.trim()?.ifEmpty { "udp" } ?: "udp",
        obfs = obfs,
        obfsPrefix = obfsPrefix.orEmpty().trim(),
        sni = sni?.trim()?.ifEmpty { null },
        pin = pin?.trim()?.ifEmpty { null },
        look = look?.trim()?.ifEmpty { null },
        hello = hello?.trim()?.ifEmpty { null },
        ip = ip?.trim()?.ifEmpty { null },
        also =
            also
                .map { it.trim() }
                .filter { it.isNotEmpty() }
                .joinToString(",")
                .ifEmpty { null },
        via = viaPassword?.trim()?.ifEmpty { null },
    )

internal fun AppNodeInput.mergeValidatedNode(validated: TsubasaParsedNode): AppNodeInput =
    copy(
        name = validated.name.ifBlank { name },
        server = validated.server.ifBlank { server },
        password = validated.password.ifBlank { password.orEmpty() }.ifBlank { null },
        viaPassword = validated.via?.ifBlank { null } ?: viaPassword,
        transport = validated.transport.ifBlank { transport.orEmpty() }.ifBlank { null },
        obfs = validated.obfs,
        obfsPrefix = validated.obfsPrefix.ifBlank { null },
        sni = validated.sni?.ifBlank { null },
        pin = validated.pin?.ifBlank { null },
        look = validated.look?.ifBlank { null },
        hello = validated.hello?.ifBlank { null },
        ip = validated.ip?.ifBlank { null },
        also =
            validated.also
                ?.split(',')
                ?.map { it.trim() }
                ?.filter { it.isNotEmpty() }
                .orEmpty(),
    )

internal fun VpnServiceSnapshot.toRuntimeStatus(): VpnRuntimeStatus {
    val mappedState =
        when (state) {
            VpnTunnelState.DISCONNECTED -> VpnLifecycleState.DISCONNECTED
            VpnTunnelState.CONNECTING -> VpnLifecycleState.CONNECTING
            VpnTunnelState.CONNECTED -> VpnLifecycleState.CONNECTED
            VpnTunnelState.DISCONNECTING -> VpnLifecycleState.DISCONNECTING
            VpnTunnelState.ERROR -> VpnLifecycleState.DISCONNECTED
        }
    return VpnRuntimeStatus(
        state = mappedState,
        connectedSinceEpochMillis = connectedSinceEpochMs.takeIf { it > 0L },
        lastError = lastError,
    )
}
