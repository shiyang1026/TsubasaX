package io.github.shiyang1026.tsubasax.vpn.bridge

object CoreMemoryPressure {
    const val NORMAL = 0
    const val WARNING = 1
    const val CRITICAL = 2
}

object CoreInterfaceType {
    const val WIFI = 0
    const val CELLULAR = 1
    const val ETHERNET = 2
    const val OTHER = 3
}

object CoreLinkFlags {
    const val IFF_UP = 0x1
    const val IFF_BROADCAST = 0x2
    const val IFF_LOOPBACK = 0x8
    const val IFF_POINTOPOINT = 0x10
    const val IFF_RUNNING = 0x40
    const val IFF_MULTICAST = 0x1000
}

data class CoreSetupOptions(
    val basePath: String,
    val workingPath: String,
    val tempPath: String,
    val fixAndroidStack: Boolean = true,
    val memoryLimitBytes: Long = DEFAULT_ANDROID_MEMORY_LIMIT_BYTES,
    val gcPercent: Int = DEFAULT_ANDROID_GC_PERCENT,
    val maxProcs: Int = DEFAULT_ANDROID_MAX_PROCS,
) {
    companion object {
        const val DEFAULT_ANDROID_MEMORY_LIMIT_BYTES = 48L * 1024 * 1024
        const val DEFAULT_ANDROID_GC_PERCENT = 50
        const val DEFAULT_ANDROID_MAX_PROCS = 2

        const val MAIN_PROCESS_MEMORY_LIMIT_BYTES = 24L * 1024 * 1024
        const val MAIN_PROCESS_GC_PERCENT = 30
        const val MAIN_PROCESS_MAX_PROCS = 1
    }
}

data class CoreRoutePrefix(
    val address: String,
    val prefix: Int,
)

data class CoreTunOptions(
    val inet4Addresses: List<CoreRoutePrefix> = emptyList(),
    val inet6Addresses: List<CoreRoutePrefix> = emptyList(),
    val dnsServers: List<String> = emptyList(),
    val mtu: Int = 0,
    val autoRoute: Boolean = true,
    val strictRoute: Boolean = false,
    val inet4RouteRanges: List<CoreRoutePrefix> = emptyList(),
    val inet6RouteRanges: List<CoreRoutePrefix> = emptyList(),
    val includePackages: List<String> = emptyList(),
    val excludePackages: List<String> = emptyList(),
    val httpProxyEnabled: Boolean = false,
    val httpProxyServer: String = "",
    val httpProxyPort: Int = 0,
)

data class CoreNetworkInterface(
    val index: Int,
    val mtu: Int,
    val name: String,
    val addresses: List<String>,
    val flags: Int,
    val type: Int,
    val dnsServers: List<String> = emptyList(),
    val gateways: List<String> = emptyList(),
    val metered: Boolean = false,
)

fun interface CoreInterfaceUpdateListener {
    fun updateDefaultInterface(
        interfaceName: String,
        interfaceIndex: Int,
        isExpensive: Boolean,
        isConstrained: Boolean,
    )
}

interface CorePlatformAdapter {
    fun usePlatformAutoDetectInterfaceControl(): Boolean

    fun autoDetectInterfaceControl(fd: Int)

    fun openTun(options: CoreTunOptions): Int

    fun startDefaultInterfaceMonitor(listener: CoreInterfaceUpdateListener)

    fun closeDefaultInterfaceMonitor(listener: CoreInterfaceUpdateListener)

    fun getInterfaces(): List<CoreNetworkInterface>

    fun underNetworkExtension(): Boolean = false

    fun includeAllNetworks(): Boolean = false

    fun clearDNSCache() = Unit

    fun writeLog(
        level: Int,
        message: String,
    )
}

open class CoreBridgeException(
    message: String,
    cause: Throwable? = null,
) : Exception(message, cause)

class CoreBridgeUnavailableException(
    message: String,
    cause: Throwable? = null,
) : CoreBridgeException(message, cause)
