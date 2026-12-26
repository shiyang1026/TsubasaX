package io.github.shiyang1026.tsubasax.vpn

import android.content.pm.PackageManager
import android.os.Build
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreRoutePrefix
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreTunOptions
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class VpnBuilderConfiguratorTest {
    private class FakeVpnBuilderTarget(
        private val missingPackages: Set<String> = emptySet(),
    ) : VpnBuilderTarget {
        var capturedSession: String = ""
        var capturedMtu: Int = 0
        val addresses = ArrayList<CoreRoutePrefix>()
        val dnsServers = ArrayList<String>()
        val routes = ArrayList<CoreRoutePrefix>()
        val allowedPackages = ArrayList<String>()
        val disallowedPackages = ArrayList<String>()
        var capturedMetered: Boolean? = null
        var capturedHttpProxy: Pair<String, Int>? = null

        override fun setSession(session: String) {
            capturedSession = session
        }

        override fun setMtu(mtu: Int) {
            capturedMtu = mtu
        }

        override fun addAddress(
            address: String,
            prefixLength: Int,
        ) {
            addresses.add(CoreRoutePrefix(address, prefixLength))
        }

        override fun addDnsServer(address: String) {
            dnsServers.add(address)
        }

        override fun addRoute(
            address: String,
            prefixLength: Int,
        ) {
            routes.add(CoreRoutePrefix(address, prefixLength))
        }

        override fun addAllowedApplication(packageName: String) {
            if (packageName in missingPackages) {
                throw PackageManager.NameNotFoundException(packageName)
            }
            allowedPackages.add(packageName)
        }

        override fun addDisallowedApplication(packageName: String) {
            if (packageName in missingPackages) {
                throw PackageManager.NameNotFoundException(packageName)
            }
            disallowedPackages.add(packageName)
        }

        override fun setMetered(isMetered: Boolean) {
            capturedMetered = isMetered
        }

        override fun setHttpProxy(
            host: String,
            port: Int,
        ) {
            capturedHttpProxy = host to port
        }
    }

    @Test
    fun configuresRoutesAddressesDnsAndApi29Features() {
        val target = FakeVpnBuilderTarget()
        val options =
            CoreTunOptions(
                inet4Addresses = listOf(CoreRoutePrefix("172.19.0.1", 30)),
                inet6Addresses = listOf(CoreRoutePrefix("fdfe:dcba:9876::1", 126)),
                dnsServers = listOf("172.19.0.2"),
                mtu = 1280,
                autoRoute = true,
                inet4RouteRanges = listOf(CoreRoutePrefix("1.0.0.0", 8), CoreRoutePrefix("198.18.0.0", 15)),
                inet6RouteRanges = listOf(CoreRoutePrefix("2000::", 3)),
                httpProxyEnabled = true,
                httpProxyServer = "127.0.0.1",
                httpProxyPort = 7890,
            )

        VpnBuilderConfigurator.configure(
            target = target,
            options = options,
            selfPackageName = SELF_PKG,
            sdkInt = Build.VERSION_CODES.UPSIDE_DOWN_CAKE,
        )

        assertEquals("TsubasaX", target.capturedSession)
        assertEquals(1280, target.capturedMtu)
        assertEquals(2, target.addresses.size)
        assertEquals(listOf("172.19.0.2"), target.dnsServers)
        assertEquals(3, target.routes.size)
        assertEquals(false, target.capturedMetered)
        assertEquals("127.0.0.1" to 7890, target.capturedHttpProxy)
        assertTrue(target.allowedPackages.isEmpty())
        assertEquals(listOf(SELF_PKG), target.disallowedPackages)
    }

    @Test
    fun enforcesMutualExclusionAndPreventsSelfLoopInIncludeMode() {
        val target = FakeVpnBuilderTarget()
        val options =
            CoreTunOptions(
                mtu = 0,
                autoRoute = false,
                includePackages = listOf(SELF_PKG, "com.example.browser", "com.example.chat"),
                excludePackages = listOf("com.example.bank"),
            )

        VpnBuilderConfigurator.configure(
            target = target,
            options = options,
            selfPackageName = SELF_PKG,
            sdkInt = Build.VERSION_CODES.P,
        )

        assertEquals(TsubasaConstants.DEFAULT_ANDROID_TUN_MTU, target.capturedMtu)
        assertTrue(target.routes.isEmpty())
        assertEquals(listOf("com.example.browser", "com.example.chat"), target.allowedPackages)
        assertTrue(target.disallowedPackages.isEmpty())
        assertFalse(SELF_PKG in target.allowedPackages)
        assertNull(target.capturedMetered)
        assertNull(target.capturedHttpProxy)
    }

    @Test
    fun fallsBackToSelfDisallowWhenIncludeListOnlyContainsSelf() {
        val resolved =
            VpnBuilderConfigurator.resolvePerApp(
                includePackages = listOf(SELF_PKG, "  "),
                excludePackages = emptyList(),
                selfPackageName = SELF_PKG,
            )

        assertTrue(resolved.allowedPackages.isEmpty())
        assertEquals(listOf(SELF_PKG), resolved.disallowedPackages)
    }

    @Test
    fun skipsMissingPackagesWithoutFailingConfiguration() {
        val missingReported = ArrayList<String>()
        val target = FakeVpnBuilderTarget(missingPackages = setOf("com.missing.app"))
        val options =
            CoreTunOptions(
                excludePackages = listOf("com.missing.app", "com.installed.app"),
            )

        VpnBuilderConfigurator.configure(
            target = target,
            options = options,
            selfPackageName = SELF_PKG,
            onPackageNotFound = { missingReported.add(it) },
        )

        assertEquals(listOf("com.missing.app"), missingReported)
        assertEquals(listOf("com.installed.app", SELF_PKG), target.disallowedPackages)
    }

    @Test
    fun fallsBackToDisallowingSelfWhenAllAllowedPackagesAreMissing() {
        val missingReported = ArrayList<String>()
        val target = FakeVpnBuilderTarget(missingPackages = setOf("com.missing.one", "com.missing.two"))
        val options =
            CoreTunOptions(
                includePackages = listOf("com.missing.one", "com.missing.two"),
            )

        VpnBuilderConfigurator.configure(
            target = target,
            options = options,
            selfPackageName = SELF_PKG,
            onPackageNotFound = { missingReported.add(it) },
        )

        assertEquals(listOf("com.missing.one", "com.missing.two"), missingReported)
        assertTrue(target.allowedPackages.isEmpty())
        assertEquals(listOf(SELF_PKG), target.disallowedPackages)
    }

    companion object {
        private const val SELF_PKG = "io.github.shiyang1026.tsubasax"
    }
}
