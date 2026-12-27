package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeException
import io.github.shiyang1026.tsubasax.vpn.bridge.CorePlatformAdapter
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreRuntimeBridge
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreSetupOptions
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreSsotBridge
import io.github.shiyang1026.tsubasax.vpn.bridge.ManagedCoreService
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class OfflineDelayProberTest {
    private class RecordingService(
        private val delaysJson: String = """{"Tokyo":42,"Osaka":88}""",
        private val failOnUrlTest: Boolean = false,
    ) : ManagedCoreService {
        var started = false
        var closed = false
        var testedGroup: String = ""

        override fun start() {
            started = true
        }

        override fun close() {
            closed = true
        }

        override fun closeIdleConnections() = Unit

        override fun handleMemoryPressure(level: Int) = Unit

        override fun resetNetwork() = Unit

        override fun statusSnapshotJson(): String = "{}"

        override fun groupsSnapshotJson(): String = "{}"

        override fun connectionsSnapshotJson(limit: Int): String = "{}"

        override fun setOutboundMode(mode: String) = Unit

        override fun selectOutbound(
            groupTag: String,
            outboundTag: String,
        ) = Unit

        override fun closeConnection(id: String) = Unit

        override fun closeAllConnections() = Unit

        override fun closeMatchingConnectionsJson(requestJson: String): String = "{}"

        override fun invokeControlRoute(
            method: String,
            pathAndQuery: String,
            bodyJson: String,
        ): String = "{}"

        override fun urlTestOutbound(
            tag: String,
            testUrl: String,
            timeoutMs: Int,
        ): Int = 0

        override fun urlTestGroupJson(
            groupTag: String,
            testUrl: String,
            timeoutMs: Int,
        ): String {
            testedGroup = groupTag
            if (failOnUrlTest) {
                throw CoreBridgeException("probe failed")
            }
            return delaysJson
        }

        override fun tryRuleJson(
            domain: String,
            ip: String,
            network: String,
            process: String,
            port: Int,
        ): String = "{}"

        override fun dnsDecisionsJson(limit: Int): String = "{}"
    }

    private class FakeRuntimeBridge(
        private val service: RecordingService,
    ) : CoreRuntimeBridge {
        override val isNativeCoreAvailable: Boolean = true
        var setupCount = 0
        var freeMemoryCount = 0
        var lastPlatform: CorePlatformAdapter? = null

        override fun setup(options: CoreSetupOptions) {
            setupCount++
        }

        override fun checkConfig(configJson: String) = Unit

        override fun newService(
            configJson: String,
            platform: CorePlatformAdapter?,
        ): ManagedCoreService {
            lastPlatform = platform
            return service
        }

        override fun freeOSMemory() {
            freeMemoryCount++
        }

        override fun handleMemoryPressure(level: Int) = Unit

        override fun readProcessFootprint(): Long = 0L

        override fun version(): String = "test"
    }

    private class FakeSsotBridge(
        private val profileResponseJson: String = """{"config_json":"{\"inbounds\":[]}","server_hosts":[]}""",
    ) : CoreSsotBridge {
        var lastDelayProbeRequestJson: String = ""

        override fun buildCoreProfileJson(requestJson: String): String = ""

        override fun buildDelayProbeProfileJson(requestJson: String): String {
            lastDelayProbeRequestJson = requestJson
            return profileResponseJson
        }

        override fun exportConfigBackupJson(requestJson: String): String = ""

        override fun validateConfigBackupJson(backupJson: String): String = ""

        override fun parseTsubasaUriJson(raw: String): String = ""

        override fun parseTsubasaSubscriptionJson(raw: ByteArray): String = ""

        override fun validateTsubasaNodeJson(nodeJson: String): String = ""

        override fun formatTsubasaUriJson(nodeJson: String): String = ""

        override fun deriveTsubasaPsk(password: String): String = ""

        override fun ensureBaselineRulesets(dir: String): String = ""

        override fun syncRulesetsJson(requestJson: String): String = ""

        override fun deleteCustomRuleset(
            dir: String,
            tag: String,
        ) = Unit

        override fun validateSrs(data: ByteArray) = Unit

        override fun validateAndCompileRuleSet(
            data: ByteArray,
            format: String,
        ): ByteArray = ByteArray(0)
    }

    @Test
    fun probesNodesAndReleasesTemporaryServiceAndMemory() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val service = RecordingService()
            val runtime = FakeRuntimeBridge(service)
            val ssot = FakeSsotBridge()
            val prober =
                OfflineDelayProber(
                    runtimeBridge = runtime,
                    ssotBridge = ssot,
                    setupOptionsProvider = { CoreSetupOptions("/b", "/w", "/t") },
                    ioDispatcher = dispatcher,
                )

            val config =
                AppConfig(
                    manualNodes =
                        listOf(
                            AppNodeInput(name = "Tokyo", server = "198.51.100.1:443"),
                            AppNodeInput(name = "Osaka", server = "198.51.100.2:443"),
                        ),
                )

            val result = prober.probeNodes(config)

            assertEquals(mapOf("Tokyo" to 42, "Osaka" to 88), result)
            assertEquals(TsubasaConstants.GROUP_DEFAULT, service.testedGroup)
            assertNull(runtime.lastPlatform)
            assertTrue(service.started)
            assertTrue(service.closed)
            assertEquals(1, runtime.setupCount)
            assertEquals(1, runtime.freeMemoryCount)
        }

    @Test
    fun closesServiceAndFreesMemoryEvenWhenProbeFails() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val service = RecordingService(failOnUrlTest = true)
            val runtime = FakeRuntimeBridge(service)
            val ssot = FakeSsotBridge()
            val prober =
                OfflineDelayProber(
                    runtimeBridge = runtime,
                    ssotBridge = ssot,
                    setupOptionsProvider = { CoreSetupOptions("/b", "/w", "/t") },
                    ioDispatcher = dispatcher,
                )

            val config = AppConfig(manualNodes = listOf(AppNodeInput(name = "Tokyo", server = "198.51.100.1:443")))

            try {
                prober.probeNodes(config)
                fail("Expected CoreBridgeException")
            } catch (ex: CoreBridgeException) {
                assertTrue(ex.message.orEmpty().contains("probe failed"))
            }

            assertTrue(service.closed)
            assertEquals(1, runtime.freeMemoryCount)
        }

    @Test
    fun returnsEmptyMapWhenConfigHasNoActiveNodes() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val service = RecordingService()
            val runtime = FakeRuntimeBridge(service)
            val ssot = FakeSsotBridge()
            val prober =
                OfflineDelayProber(
                    runtimeBridge = runtime,
                    ssotBridge = ssot,
                    setupOptionsProvider = { CoreSetupOptions("/b", "/w", "/t") },
                    ioDispatcher = dispatcher,
                )

            val result = prober.probeNodes(AppConfig())

            assertTrue(result.isEmpty())
            assertEquals(0, runtime.setupCount)
            assertEquals(0, runtime.freeMemoryCount)
        }
}
