package io.github.shiyang1026.tsubasax.vpn.bridge

interface ManagedCoreLifecycle {
    @Throws(CoreBridgeException::class)
    fun start()

    @Throws(CoreBridgeException::class)
    fun close()

    fun closeIdleConnections()

    fun handleMemoryPressure(level: Int)

    @Throws(CoreBridgeException::class)
    fun resetNetwork()
}

interface ManagedCoreService : ManagedCoreLifecycle {
    @Throws(CoreBridgeException::class)
    fun statusSnapshotJson(): String

    @Throws(CoreBridgeException::class)
    fun groupsSnapshotJson(): String

    @Throws(CoreBridgeException::class)
    fun connectionsSnapshotJson(limit: Int): String

    @Throws(CoreBridgeException::class)
    fun setOutboundMode(mode: String)

    @Throws(CoreBridgeException::class)
    fun selectOutbound(
        groupTag: String,
        outboundTag: String,
    )

    @Throws(CoreBridgeException::class)
    fun closeConnection(id: String)

    @Throws(CoreBridgeException::class)
    fun closeAllConnections()

    @Throws(CoreBridgeException::class)
    fun closeMatchingConnectionsJson(requestJson: String): String

    @Throws(CoreBridgeException::class)
    fun urlTestOutbound(
        tag: String,
        testUrl: String,
        timeoutMs: Int,
    ): Int

    @Throws(CoreBridgeException::class)
    fun urlTestGroupJson(
        groupTag: String,
        testUrl: String,
        timeoutMs: Int,
    ): String

    @Throws(CoreBridgeException::class)
    fun tryRuleJson(
        domain: String,
        ip: String,
        network: String,
        process: String,
        port: Int,
    ): String

    @Throws(CoreBridgeException::class)
    fun dnsDecisionsJson(limit: Int): String

    @Throws(CoreBridgeException::class)
    fun invokeControlRoute(
        method: String,
        pathAndQuery: String,
        bodyJson: String,
    ): String
}

interface CoreRuntimeBridge {
    val isNativeCoreAvailable: Boolean

    @Throws(CoreBridgeException::class)
    fun setup(options: CoreSetupOptions)

    @Throws(CoreBridgeException::class)
    fun checkConfig(configJson: String)

    @Throws(CoreBridgeException::class)
    fun newService(
        configJson: String,
        platform: CorePlatformAdapter? = null,
    ): ManagedCoreService

    fun freeOSMemory()

    fun handleMemoryPressure(level: Int)

    fun readProcessFootprint(): Long

    fun version(): String
}

interface CoreSsotBridge {
    @Throws(CoreBridgeException::class)
    fun buildCoreProfileJson(requestJson: String): String

    @Throws(CoreBridgeException::class)
    fun buildDelayProbeProfileJson(requestJson: String): String

    @Throws(CoreBridgeException::class)
    fun exportConfigBackupJson(requestJson: String): String

    @Throws(CoreBridgeException::class)
    fun validateConfigBackupJson(backupJson: String): String

    @Throws(CoreBridgeException::class)
    fun parseTsubasaUriJson(raw: String): String

    @Throws(CoreBridgeException::class)
    fun parseTsubasaSubscriptionJson(raw: ByteArray): String

    @Throws(CoreBridgeException::class)
    fun validateTsubasaNodeJson(nodeJson: String): String

    @Throws(CoreBridgeException::class)
    fun formatTsubasaUriJson(nodeJson: String): String

    @Throws(CoreBridgeException::class)
    fun deriveTsubasaPsk(password: String): String

    @Throws(CoreBridgeException::class)
    fun ensureBaselineRulesets(dir: String): String

    @Throws(CoreBridgeException::class)
    fun syncRulesetsJson(requestJson: String): String

    @Throws(CoreBridgeException::class)
    fun deleteCustomRuleset(
        dir: String,
        tag: String,
    )

    @Throws(CoreBridgeException::class)
    fun validateSrs(data: ByteArray)

    @Throws(CoreBridgeException::class)
    fun validateAndCompileRuleSet(
        data: ByteArray,
        format: String,
    ): ByteArray
}
