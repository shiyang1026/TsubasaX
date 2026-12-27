package io.github.shiyang1026.tsubasax.vpn.bridge

import io.github.shiyang1026.tsubasax.vpn.bridge.fakego.Libtsubasax
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.nio.charset.StandardCharsets

class ReflectiveLibTsubasaBridgeTest {
    @Test
    fun missingNativePackageReportsUnavailableAndThrowsTypedException() {
        val bridge = ReflectiveLibTsubasaBridge(packageName = "io.github.shiyang1026.nonexistent")
        assertFalse(bridge.isNativeCoreAvailable)
        assertEquals(ReflectiveLibTsubasaBridge.UNAVAILABLE_VERSION, bridge.version())
        assertEquals(0L, bridge.readProcessFootprint())
        bridge.freeOSMemory()
        bridge.handleMemoryPressure(CoreMemoryPressure.WARNING)

        try {
            bridge.buildCoreProfileJson("{}")
            fail("Expected CoreBridgeUnavailableException")
        } catch (ex: CoreBridgeUnavailableException) {
            assertTrue(ex.message.orEmpty().contains("Libtsubasax"))
        }
    }

    @Test
    fun bindsAllStaticSsotRuntimeAndBoxServiceMethodsWithGomobileNames() {
        val bridge = ReflectiveLibTsubasaBridge(packageName = FAKE_PACKAGE)
        assertTrue(bridge.isNativeCoreAvailable)

        bridge.setup(
            CoreSetupOptions(
                basePath = "/base",
                workingPath = "/work",
                tempPath = "/tmp",
                fixAndroidStack = true,
                memoryLimitBytes = 64L * 1024 * 1024,
                gcPercent = 65,
                maxProcs = 2,
            ),
        )
        val setup = Libtsubasax.lastSetup
        assertNotNull(setup)
        assertEquals("/base", setup?.basePathValue)
        assertEquals("/work", setup?.workingPathValue)
        assertEquals("/tmp", setup?.tempPathValue)
        assertEquals(true, setup?.fixAndroidStackValue)
        assertEquals(64L * 1024 * 1024, setup?.memoryLimitBytesValue)
        assertEquals(65, setup?.gcPercentValue)
        assertEquals(2, setup?.maxProcsValue)

        assertEquals("1.0.0-test", bridge.version())
        assertEquals(42L * 1024 * 1024, bridge.readProcessFootprint())
        bridge.checkConfig("{}")
        bridge.handleMemoryPressure(CoreMemoryPressure.CRITICAL)
        assertEquals(CoreMemoryPressure.CRITICAL, Libtsubasax.lastGlobalPressure)

        val freeBefore = Libtsubasax.freeMemoryCount
        assertEquals("""{"config_json":"req"}""", bridge.buildCoreProfileJson("req"))
        assertEquals("""{"config_json":"probe"}""", bridge.buildDelayProbeProfileJson("probe"))
        assertEquals("exported:b", bridge.exportConfigBackupJson("b"))
        assertEquals("validated:b", bridge.validateConfigBackupJson("b"))
        assertEquals("parsed:tsubasa://a", bridge.parseTsubasaUriJson("tsubasa://a"))
        assertEquals("sub:body", bridge.parseTsubasaSubscriptionJson("body".toByteArray(StandardCharsets.UTF_8)))
        assertEquals("valid-node:n", bridge.validateTsubasaNodeJson("n"))
        assertEquals("formatted:n", bridge.formatTsubasaUriJson("n"))
        assertEquals("psk:pw", bridge.deriveTsubasaPsk("pw"))
        assertEquals("baseline:/rs", bridge.ensureBaselineRulesets("/rs"))
        assertEquals("sync:s", bridge.syncRulesetsJson("s"))
        assertEquals(freeBefore + 6, Libtsubasax.freeMemoryCount)
        bridge.deleteCustomRuleset("/rs", "custom-ads")
        bridge.validateSrs(byteArrayOf(1, 2, 3))
        assertEquals(
            "source:3",
            String(bridge.validateAndCompileRuleSet(byteArrayOf(1, 2, 3), "source"), StandardCharsets.UTF_8),
        )
    }

    @Test
    fun bindsBoxServiceAndPlatformProxyRoundTrip() {
        val bridge = ReflectiveLibTsubasaBridge(packageName = FAKE_PACKAGE)
        val protectedFds = ArrayList<Int>()
        val capturedLogs = ArrayList<Pair<Int, String>>()
        var capturedTunOptions: CoreTunOptions? = null
        val adapter =
            object : CorePlatformAdapter {
                override fun usePlatformAutoDetectInterfaceControl(): Boolean = true

                override fun autoDetectInterfaceControl(fd: Int) {
                    protectedFds.add(fd)
                }

                override fun openTun(options: CoreTunOptions): Int {
                    capturedTunOptions = options
                    return 99
                }

                override fun startDefaultInterfaceMonitor(listener: CoreInterfaceUpdateListener) {
                    listener.updateDefaultInterface("wlan0", 7, false, false)
                }

                override fun closeDefaultInterfaceMonitor(listener: CoreInterfaceUpdateListener) = Unit

                override fun getInterfaces(): List<CoreNetworkInterface> =
                    listOf(
                        CoreNetworkInterface(
                            index = 7,
                            mtu = 1500,
                            name = "wlan0",
                            addresses = listOf("192.168.1.2/24"),
                            flags = CoreLinkFlags.IFF_UP or CoreLinkFlags.IFF_RUNNING,
                            type = CoreInterfaceType.WIFI,
                            dnsServers = listOf("192.168.1.1"),
                            gateways = listOf("192.168.1.1"),
                            metered = false,
                        ),
                    )

                override fun writeLog(
                    level: Int,
                    message: String,
                ) {
                    capturedLogs.add(level to message)
                }
            }

        val svc = bridge.newService("""{"inbounds":[]}""", adapter)
        svc.start()
        assertEquals(listOf(77), protectedFds)
        assertEquals(99, Libtsubasax.lastService?.capturedTunFd)
        assertEquals(1, Libtsubasax.lastService?.capturedInterfacesCount)
        assertEquals("wlan0#7:false:false", Libtsubasax.lastDefaultInterface)
        assertEquals(listOf(4 to "hello from go"), capturedLogs)
        assertEquals(1280, capturedTunOptions?.mtu)
        assertEquals(listOf("172.19.0.2"), capturedTunOptions?.dnsServers)
        assertEquals(listOf("com.example.exclude"), capturedTunOptions?.excludePackages)
        assertEquals(7890, capturedTunOptions?.httpProxyPort)

        assertEquals("""{"mode":"rule"}""", svc.statusSnapshotJson())
        assertEquals("""{"groups":[]}""", svc.groupsSnapshotJson())
        assertEquals("""{"total_count":50,"connections":[]}""", svc.connectionsSnapshotJson(50))
        svc.setOutboundMode("global")
        svc.selectOutbound("默认出口", "Tokyo")
        svc.closeConnection("conn-1")
        svc.closeAllConnections()
        assertTrue(svc.closeMatchingConnectionsJson("match").contains("match"))
        assertTrue(svc.urlTestOutbound("Tokyo", "https://example.com", 3000) > 3000)
        assertEquals("""{"默认出口":4000}""", svc.urlTestGroupJson("默认出口", "https://example.com", 4000))
        assertTrue(svc.tryRuleJson("example.com", "", "tcp", "", 443).contains("example.com"))
        assertEquals("""{"capacity":25,"decisions":[]}""", svc.dnsDecisionsJson(25))
        svc.handleMemoryPressure(CoreMemoryPressure.WARNING)
        svc.closeIdleConnections()
        svc.resetNetwork()
        svc.close()

        assertEquals(true, Libtsubasax.lastService?.closed)
        assertEquals("global", Libtsubasax.lastService?.lastMode)
        assertEquals("默认出口->Tokyo", Libtsubasax.lastService?.lastSelected)
    }

    @Test
    fun unwrapsInvocationTargetExceptionIntoCoreBridgeException() {
        val bridge = ReflectiveLibTsubasaBridge(packageName = FAKE_PACKAGE)
        try {
            bridge.checkConfig("INVALID")
            fail("Expected CoreBridgeException")
        } catch (ex: CoreBridgeException) {
            assertTrue(ex.message.orEmpty().contains("bad config"))
        }
    }

    @Test
    fun reflectiveCoreServiceInvokesControlRouteAndFallsBackOnLegacyBoxService() {
        val bridge = ReflectiveLibTsubasaBridge(packageName = FAKE_PACKAGE)
        val svc = bridge.newService("""{"inbounds":[]}""", null)
        assertEquals(
            """{"method":"POST","path":"/tsubasax/mesh/create","body_len":16}""",
            svc.invokeControlRoute("POST", "/tsubasax/mesh/create", """{"name":"pixel"}"""),
        )

        val legacyBox =
            object {
                @Suppress("unused")
                fun queryControlRoute(pathAndQuery: String): ByteArray =
                    """{"legacy":"$pathAndQuery"}""".toByteArray(StandardCharsets.UTF_8)
            }
        val legacyService = ReflectiveCoreService(legacyBox)
        assertEquals(
            """{"legacy":"/tsubasax/mesh/status"}""",
            legacyService.invokeControlRoute("GET", "/tsubasax/mesh/status", ""),
        )
        try {
            legacyService.invokeControlRoute("POST", "/tsubasax/mesh/create", "{}")
            fail("Expected CoreBridgeException for POST on legacy AAR")
        } catch (ex: CoreBridgeException) {
            assertTrue(ex.message.orEmpty().contains("POST"))
        }
    }

    companion object {
        private const val FAKE_PACKAGE = "io.github.shiyang1026.tsubasax.vpn.bridge.fakego"
    }
}
