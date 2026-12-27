@file:Suppress("unused", "FunctionName")

package io.github.shiyang1026.tsubasax.vpn.bridge.fakego

import java.nio.charset.StandardCharsets

interface StringIterator {
    fun len(): Int

    fun hasNext(): Boolean

    fun next(): String
}

class RoutePrefix(
    private val addr: String,
    private val prefixLen: Int,
) {
    fun address(): String = addr

    fun prefix(): Int = prefixLen
}

interface RoutePrefixIterator {
    fun len(): Int

    fun hasNext(): Boolean

    fun next(): RoutePrefix?
}

interface TunOptions {
    fun getInet4Address(): RoutePrefixIterator

    fun getInet6Address(): RoutePrefixIterator

    fun getDNSServerAddress(): StringIterator

    fun getMTU(): Int

    fun getAutoRoute(): Boolean

    fun getStrictRoute(): Boolean

    fun getInet4RouteRange(): RoutePrefixIterator

    fun getInet6RouteRange(): RoutePrefixIterator

    fun getIncludePackage(): StringIterator

    fun getExcludePackage(): StringIterator

    fun isHTTPProxyEnabled(): Boolean

    fun getHTTPProxyServer(): String

    fun getHTTPProxyServerPort(): Int
}

interface InterfaceUpdateListener {
    fun updateDefaultInterface(
        interfaceName: String,
        interfaceIndex: Int,
        isExpensive: Boolean,
        isConstrained: Boolean,
    )
}

class NetworkInterface {
    var indexValue: Int = 0
    var mtuValue: Int = 0
    var nameValue: String = ""
    var addressesValue: StringIterator? = null
    var flagsValue: Int = 0
    var typeValue: Int = 0
    var dnsServerValue: StringIterator? = null
    var gatewayValue: StringIterator? = null
    var meteredValue: Boolean = false

    fun setIndex(v: Int) {
        indexValue = v
    }

    fun setMTU(v: Int) {
        mtuValue = v
    }

    fun setName(v: String) {
        nameValue = v
    }

    fun setAddresses(v: StringIterator) {
        addressesValue = v
    }

    fun setFlags(v: Int) {
        flagsValue = v
    }

    fun setType(v: Int) {
        typeValue = v
    }

    fun setDNSServer(v: StringIterator) {
        dnsServerValue = v
    }

    fun setGateway(v: StringIterator) {
        gatewayValue = v
    }

    fun setMetered(v: Boolean) {
        meteredValue = v
    }
}

interface NetworkInterfaceIterator {
    fun hasNext(): Boolean

    fun next(): NetworkInterface?
}

interface PlatformInterface {
    fun usePlatformAutoDetectInterfaceControl(): Boolean

    fun autoDetectInterfaceControl(fd: Int)

    fun openTun(options: TunOptions): Int

    fun startDefaultInterfaceMonitor(listener: InterfaceUpdateListener)

    fun closeDefaultInterfaceMonitor(listener: InterfaceUpdateListener)

    fun getInterfaces(): NetworkInterfaceIterator

    fun underNetworkExtension(): Boolean

    fun includeAllNetworks(): Boolean

    fun clearDNSCache()

    fun writeLog(
        level: Int,
        message: String,
    )
}

class SetupOptions {
    var basePathValue: String = ""
    var workingPathValue: String = ""
    var tempPathValue: String = ""
    var fixAndroidStackValue: Boolean = false
    var memoryLimitBytesValue: Long = 0L
    var gcPercentValue: Int = 0
    var maxProcsValue: Int = 0

    fun setBasePath(v: String) {
        basePathValue = v
    }

    fun setWorkingPath(v: String) {
        workingPathValue = v
    }

    fun setTempPath(v: String) {
        tempPathValue = v
    }

    fun setFixAndroidStack(v: Boolean) {
        fixAndroidStackValue = v
    }

    fun setMemoryLimitBytes(v: Long) {
        memoryLimitBytesValue = v
    }

    fun setGCPercent(v: Int) {
        gcPercentValue = v
    }

    fun setMaxProcs(v: Int) {
        maxProcsValue = v
    }
}

class BoxService(
    private val platform: PlatformInterface?,
) {
    var started = false
    var closed = false
    var lastPressure = -1
    var lastMode = ""
    var lastSelected = ""
    var networkResets = 0
    var capturedTunFd = -1
    var capturedInterfacesCount = 0

    fun start() {
        started = true
        if (platform != null) {
            platform.usePlatformAutoDetectInterfaceControl()
            platform.autoDetectInterfaceControl(77)
            capturedTunFd = platform.openTun(FakeTunOptions())
            val it = platform.getInterfaces()
            while (it.hasNext()) {
                if (it.next() != null) {
                    capturedInterfacesCount++
                }
            }
            platform.startDefaultInterfaceMonitor(
                object : InterfaceUpdateListener {
                    override fun updateDefaultInterface(
                        interfaceName: String,
                        interfaceIndex: Int,
                        isExpensive: Boolean,
                        isConstrained: Boolean,
                    ) {
                        Libtsubasax.lastDefaultInterface = "$interfaceName#$interfaceIndex:$isExpensive:$isConstrained"
                    }
                },
            )
            platform.writeLog(4, "hello from go")
        }
    }

    fun close() {
        closed = true
    }

    fun closeIdleConnections() {
        Libtsubasax.idleClosedCount++
    }

    fun handleMemoryPressure(level: Int) {
        lastPressure = level
    }

    fun resetNetwork() {
        networkResets++
    }

    fun statusSnapshotJSON(): ByteArray = """{"mode":"rule"}""".toByteArray(StandardCharsets.UTF_8)

    fun groupsSnapshotJSON(): ByteArray = """{"groups":[]}""".toByteArray(StandardCharsets.UTF_8)

    fun connectionsSnapshotJSON(limit: Int): ByteArray =
        """{"total_count":$limit,"connections":[]}""".toByteArray(StandardCharsets.UTF_8)

    fun setOutboundMode(mode: String) {
        lastMode = mode
    }

    fun selectOutbound(
        groupTag: String,
        outboundTag: String,
    ) {
        lastSelected = "$groupTag->$outboundTag"
    }

    fun closeConnection(id: String) {
        Libtsubasax.lastClosedConnection = id
    }

    fun closeAllConnections() {
        Libtsubasax.allClosedCount++
    }

    fun closeMatchingConnectionsJSON(requestJson: String): ByteArray =
        """{"closed":1,"closed_ids":["$requestJson"]}""".toByteArray(StandardCharsets.UTF_8)

    fun urlTestOutbound(
        tag: String,
        testUrl: String,
        timeoutMs: Int,
    ): Int = tag.length + testUrl.length + timeoutMs

    fun urlTestGroupJSON(
        groupTag: String,
        testUrl: String,
        timeoutMs: Int,
    ): ByteArray = """{"$groupTag":$timeoutMs}""".toByteArray(StandardCharsets.UTF_8)

    fun tryRuleJSON(
        domain: String,
        ip: String,
        network: String,
        process: String,
        port: Int,
    ): ByteArray = """{"domain":"$domain","port":$port,"network":"$network"}""".toByteArray(StandardCharsets.UTF_8)

    fun dnsDecisionsJSON(limit: Int): ByteArray =
        """{"capacity":$limit,"decisions":[]}""".toByteArray(StandardCharsets.UTF_8)

    fun queryControlRoute(pathAndQuery: String): ByteArray =
        """{"fallback_get":"$pathAndQuery"}""".toByteArray(StandardCharsets.UTF_8)

    fun invokeControlRoute(
        method: String,
        pathAndQuery: String,
        bodyJson: String,
    ): ByteArray =
        """{"method":"$method","path":"$pathAndQuery","body_len":${bodyJson.length}}"""
            .toByteArray(StandardCharsets.UTF_8)
}

private class FakeStringIterator(
    private val items: List<String>,
) : StringIterator {
    private var idx = 0

    override fun len(): Int = items.size

    override fun hasNext(): Boolean = idx < items.size

    override fun next(): String = if (idx < items.size) items[idx++] else ""
}

private class FakeRoutePrefixIterator(
    private val items: List<RoutePrefix>,
) : RoutePrefixIterator {
    private var idx = 0

    override fun len(): Int = items.size

    override fun hasNext(): Boolean = idx < items.size

    override fun next(): RoutePrefix? = if (idx < items.size) items[idx++] else null
}

private class FakeTunOptions : TunOptions {
    override fun getInet4Address(): RoutePrefixIterator = FakeRoutePrefixIterator(listOf(RoutePrefix("172.19.0.1", 30)))

    override fun getInet6Address(): RoutePrefixIterator = FakeRoutePrefixIterator(emptyList())

    override fun getDNSServerAddress(): StringIterator = FakeStringIterator(listOf("172.19.0.2"))

    override fun getMTU(): Int = 1280

    override fun getAutoRoute(): Boolean = true

    override fun getStrictRoute(): Boolean = false

    override fun getInet4RouteRange(): RoutePrefixIterator = FakeRoutePrefixIterator(listOf(RoutePrefix("0.0.0.0", 1)))

    override fun getInet6RouteRange(): RoutePrefixIterator = FakeRoutePrefixIterator(emptyList())

    override fun getIncludePackage(): StringIterator = FakeStringIterator(emptyList())

    override fun getExcludePackage(): StringIterator = FakeStringIterator(listOf("com.example.exclude"))

    override fun isHTTPProxyEnabled(): Boolean = true

    override fun getHTTPProxyServer(): String = "127.0.0.1"

    override fun getHTTPProxyServerPort(): Int = 7890
}

object Libtsubasax {
    @JvmStatic
    var lastSetup: SetupOptions? = null

    @JvmStatic
    var freeMemoryCount: Int = 0

    @JvmStatic
    var lastGlobalPressure: Int = -1

    @JvmStatic
    var idleClosedCount: Int = 0

    @JvmStatic
    var allClosedCount: Int = 0

    @JvmStatic
    var lastClosedConnection: String = ""

    @JvmStatic
    var lastDefaultInterface: String = ""

    @JvmStatic
    var lastService: BoxService? = null

    @JvmStatic
    var versionString: String = "1.0.0-test"

    @JvmStatic
    fun setup(options: SetupOptions) {
        lastSetup = options
    }

    @JvmStatic
    fun checkConfig(configJson: String) {
        require(configJson != "INVALID") { "bad config" }
    }

    @JvmStatic
    fun newService(
        configJson: String,
        platform: PlatformInterface?,
    ): BoxService {
        require(configJson.isNotBlank()) { "empty config" }
        val svc = BoxService(platform)
        lastService = svc
        return svc
    }

    @JvmStatic
    fun freeOSMemory() {
        freeMemoryCount++
    }

    @JvmStatic
    fun handleMemoryPressure(level: Int) {
        lastGlobalPressure = level
    }

    @JvmStatic
    fun readProcessFootprint(): Long = 42L * 1024 * 1024

    @JvmStatic
    fun version(): String = versionString

    @JvmStatic
    fun buildCoreProfileJSON(requestJson: String): String = """{"config_json":"$requestJson"}"""

    @JvmStatic
    fun buildDelayProbeProfileJSON(requestJson: String): String = """{"config_json":"$requestJson"}"""

    @JvmStatic
    fun exportConfigBackupJSON(requestJson: String): String = "exported:$requestJson"

    @JvmStatic
    fun validateConfigBackupJSON(backupJson: String): String = "validated:$backupJson"

    @JvmStatic
    fun parseTsubasaURIJSON(raw: String): String = "parsed:$raw"

    @JvmStatic
    fun parseTsubasaSubscriptionJSON(raw: ByteArray): String = "sub:${String(raw, StandardCharsets.UTF_8)}"

    @JvmStatic
    fun validateTsubasaNodeJSON(nodeJson: String): String = "valid-node:$nodeJson"

    @JvmStatic
    fun formatTsubasaURIJSON(nodeJson: String): String = "formatted:$nodeJson"

    @JvmStatic
    fun deriveTsubasaPSK(password: String): String = "psk:$password"

    @JvmStatic
    fun ensureBaselineRulesets(dir: String): String = "baseline:$dir"

    @JvmStatic
    fun syncRulesetsJSON(requestJson: String): String = "sync:$requestJson"

    @JvmStatic
    fun deleteCustomRuleset(
        dir: String,
        tag: String,
    ) {
        require(tag != "geosite-cn") { "cannot delete builtin" }
    }

    @JvmStatic
    fun validateSRS(data: ByteArray) {
        require(data.isNotEmpty()) { "empty srs" }
    }

    @JvmStatic
    fun validateAndCompileRuleSet(
        data: ByteArray,
        format: String,
    ): ByteArray = "$format:${data.size}".toByteArray(StandardCharsets.UTF_8)
}
