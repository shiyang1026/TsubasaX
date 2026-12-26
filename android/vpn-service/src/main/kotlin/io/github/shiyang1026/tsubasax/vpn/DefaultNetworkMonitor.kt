package io.github.shiyang1026.tsubasax.vpn

import android.net.ConnectivityManager
import android.net.LinkProperties
import android.net.Network
import android.net.NetworkCapabilities
import android.os.Build
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreInterfaceType
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreInterfaceUpdateListener
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreLinkFlags
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreNetworkInterface
import timber.log.Timber
import java.net.SocketException
import java.net.NetworkInterface as JavaNetworkInterface

class DefaultNetworkMonitor(
    private val connectivityManager: ConnectivityManager,
    private val onUnderlyingNetworkChanged: (Network?) -> Unit,
    private val onPhysicalNetworkSwitched: () -> Unit = {},
) {
    private data class ReportedNetworkState(
        val network: Network,
        val ifName: String,
        val ifIndex: Int,
        val isExpensive: Boolean,
        val isConstrained: Boolean,
    )

    private val lock = Any()
    private var listener: CoreInterfaceUpdateListener? = null
    private var callback: ConnectivityManager.NetworkCallback? = null
    private var currentNetwork: Network? = null
    private var lastReportedState: ReportedNetworkState? = null

    fun start(updateListener: CoreInterfaceUpdateListener) {
        synchronized(lock) {
            stopLocked()
            listener = updateListener
            val netCallback =
                object : ConnectivityManager.NetworkCallback() {
                    override fun onAvailable(network: Network) {
                        handleNetworkUpdate(network)
                    }

                    override fun onCapabilitiesChanged(
                        network: Network,
                        networkCapabilities: NetworkCapabilities,
                    ) {
                        handleNetworkUpdate(network, capabilitiesOverride = networkCapabilities)
                    }

                    override fun onLinkPropertiesChanged(
                        network: Network,
                        linkProperties: LinkProperties,
                    ) {
                        handleNetworkUpdate(network, linkPropertiesOverride = linkProperties)
                    }

                    override fun onLost(network: Network) {
                        handleNetworkLost(network)
                    }
                }
            callback = netCallback
            connectivityManager.registerDefaultNetworkCallback(netCallback)
        }
        val active = connectivityManager.activeNetwork
        if (active != null) {
            handleNetworkUpdate(active)
        }
    }

    fun stop() {
        synchronized(lock) {
            stopLocked()
        }
    }

    fun enumeratePhysicalInterfaces(): List<CoreNetworkInterface> {
        val result = ArrayList<CoreNetworkInterface>()
        val seenNames = HashSet<String>()

        @Suppress("DEPRECATION")
        val networks = connectivityManager.allNetworks
        for (network in networks) {
            toPhysicalInterfaceOrNull(network, seenNames)?.let { result.add(it) }
        }
        return result
    }

    private fun toPhysicalInterfaceOrNull(
        network: Network,
        seenNames: MutableSet<String>,
    ): CoreNetworkInterface? {
        val caps = connectivityManager.getNetworkCapabilities(network) ?: return null
        if (!isPhysicalNetwork(caps)) return null
        val props = connectivityManager.getLinkProperties(network) ?: return null
        val name = props.interfaceName?.trim().orEmpty()
        if (name.isEmpty() || !seenNames.add(name)) return null
        return buildCoreInterface(name, props, caps)
    }

    private fun stopLocked() {
        val existing = callback
        callback = null
        listener = null
        currentNetwork = null
        lastReportedState = null
        if (existing != null) {
            try {
                connectivityManager.unregisterNetworkCallback(existing)
            } catch (ex: IllegalArgumentException) {
                Timber.tag(TAG).w(ex, "network callback was already unregistered")
            }
        }
    }

    private fun handleNetworkUpdate(
        network: Network,
        capabilitiesOverride: NetworkCapabilities? = null,
        linkPropertiesOverride: LinkProperties? = null,
    ) {
        val caps = capabilitiesOverride ?: connectivityManager.getNetworkCapabilities(network) ?: return
        if (!isPhysicalNetwork(caps)) return
        val props = linkPropertiesOverride ?: connectivityManager.getLinkProperties(network) ?: return
        val ifName = props.interfaceName?.trim().orEmpty()
        if (ifName.isEmpty()) return

        val ifIndex = resolveInterfaceIndex(ifName)
        val isExpensive = !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)
        val isConstrained =
            Build.VERSION.SDK_INT >= Build.VERSION_CODES.R &&
                !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_CONGESTED)

        val nextState =
            ReportedNetworkState(
                network = network,
                ifName = ifName,
                ifIndex = ifIndex,
                isExpensive = isExpensive,
                isConstrained = isConstrained,
            )

        val (activeListener, switchedFromPrevious) =
            synchronized(lock) {
                val active = listener ?: return
                if (lastReportedState == nextState) {
                    return
                }
                val previousName = lastReportedState?.ifName
                val switched = previousName != null && previousName != ifName
                currentNetwork = network
                lastReportedState = nextState
                active to switched
            }

        onUnderlyingNetworkChanged(network)
        activeListener.updateDefaultInterface(ifName, ifIndex, isExpensive, isConstrained)
        if (switchedFromPrevious) {
            Timber.tag(TAG).i("default physical network switched to %s (index=%d)", ifName, ifIndex)
            onPhysicalNetworkSwitched()
        }
    }

    private fun handleNetworkLost(network: Network) {
        val activeListener =
            synchronized(lock) {
                if (currentNetwork != null && currentNetwork != network) {
                    return
                }
                currentNetwork = null
                lastReportedState = null
                listener
            } ?: return

        onUnderlyingNetworkChanged(null)
        activeListener.updateDefaultInterface("", INVALID_INTERFACE_INDEX, false, false)
        Timber.tag(TAG).i("default physical network lost")
    }

    private fun isPhysicalNetwork(caps: NetworkCapabilities): Boolean =
        caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_VPN) &&
            caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)

    private fun buildCoreInterface(
        name: String,
        props: LinkProperties,
        caps: NetworkCapabilities,
    ): CoreNetworkInterface {
        val javaIf = lookupJavaNetworkInterface(name)
        val index = javaIf?.index ?: 0
        val mtu = resolveMtu(props, javaIf)
        val flags = computeLinkFlags(javaIf)
        val addresses =
            props.linkAddresses.mapNotNull { linkAddr ->
                val host = linkAddr.address?.hostAddress?.substringBefore('%') ?: return@mapNotNull null
                "$host/${linkAddr.prefixLength}"
            }
        val dnsServers =
            props.dnsServers.mapNotNull { addr ->
                addr.hostAddress?.substringBefore('%')?.takeIf { it.isNotEmpty() }
            }
        val gateways =
            props.routes
                .asSequence()
                .mapNotNull { route -> route.gateway?.hostAddress?.substringBefore('%') }
                .filter { it.isNotEmpty() }
                .distinct()
                .toList()
        val metered = !caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_NOT_METERED)

        return CoreNetworkInterface(
            index = index,
            mtu = mtu,
            name = name,
            addresses = addresses,
            flags = flags,
            type = resolveInterfaceType(caps),
            dnsServers = dnsServers,
            gateways = gateways,
            metered = metered,
        )
    }

    private fun resolveMtu(
        props: LinkProperties,
        javaIf: JavaNetworkInterface?,
    ): Int {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q && props.mtu > 0) {
            return props.mtu
        }
        return try {
            javaIf?.mtu?.takeIf { it > 0 } ?: 0
        } catch (_: SocketException) {
            0
        }
    }

    private fun computeLinkFlags(javaIf: JavaNetworkInterface?): Int {
        if (javaIf == null) return CoreLinkFlags.IFF_UP or CoreLinkFlags.IFF_RUNNING
        return try {
            var flags = 0
            if (javaIf.isUp) flags = flags or CoreLinkFlags.IFF_UP or CoreLinkFlags.IFF_RUNNING
            if (javaIf.isLoopback) flags = flags or CoreLinkFlags.IFF_LOOPBACK
            if (javaIf.isPointToPoint) flags = flags or CoreLinkFlags.IFF_POINTOPOINT
            if (javaIf.supportsMulticast()) flags = flags or CoreLinkFlags.IFF_MULTICAST
            flags
        } catch (_: SocketException) {
            CoreLinkFlags.IFF_UP or CoreLinkFlags.IFF_RUNNING
        }
    }

    private fun resolveInterfaceIndex(ifName: String): Int = lookupJavaNetworkInterface(ifName)?.index ?: 0

    private fun lookupJavaNetworkInterface(ifName: String): JavaNetworkInterface? =
        try {
            JavaNetworkInterface.getByName(ifName)
        } catch (_: SocketException) {
            null
        }

    private fun resolveInterfaceType(caps: NetworkCapabilities): Int =
        when {
            caps.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) -> CoreInterfaceType.WIFI
            caps.hasTransport(NetworkCapabilities.TRANSPORT_CELLULAR) -> CoreInterfaceType.CELLULAR
            caps.hasTransport(NetworkCapabilities.TRANSPORT_ETHERNET) -> CoreInterfaceType.ETHERNET
            else -> CoreInterfaceType.OTHER
        }

    companion object {
        private const val TAG = "DefaultNetworkMonitor"
        private const val INVALID_INTERFACE_INDEX = -1
    }
}
