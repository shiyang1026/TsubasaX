package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeException
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeUnavailableException
import io.github.shiyang1026.tsubasax.vpn.bridge.ManagedCoreService
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.IOException

class VpnMemoryAndBinderTest {
    @Test
    fun watermarkPolicyEnforcesThresholdsAndCheckInterval() {
        val policy =
            VpnMemoryWatermarkPolicy(
                warningThresholdBytes = 48L * 1024 * 1024,
                criticalThresholdBytes = 64L * 1024 * 1024,
                checkIntervalMs = 30_000L,
            )

        assertEquals(MemoryReclaimAction.NONE, policy.evaluate(0L, 1_000L))
        assertEquals(MemoryReclaimAction.NONE, policy.evaluate(32L * 1024 * 1024, 1_000L))
        assertEquals(MemoryReclaimAction.NONE, policy.evaluate(80L * 1024 * 1024, 20_000L))
        assertEquals(MemoryReclaimAction.WARNING_AND_FREE, policy.evaluate(48L * 1024 * 1024, 31_000L))
        assertEquals(MemoryReclaimAction.NONE, policy.evaluate(70L * 1024 * 1024, 50_000L))
        assertEquals(MemoryReclaimAction.CRITICAL_AND_FREE, policy.evaluate(64L * 1024 * 1024, 61_000L))

        policy.reset()
        assertEquals(MemoryReclaimAction.CRITICAL_AND_FREE, policy.evaluate(64L * 1024 * 1024, 62_000L))
    }

    @Test
    fun vpnLogCodecRoundTripsSlicesToLimitAndHandlesMalformedJson() {
        val entries =
            listOf(
                TsubasaXLogEntry("2026-01-01T00:00:01.000Z", "INFO", "GoCore", "line-1"),
                TsubasaXLogEntry("2026-01-01T00:00:02.000Z", "WARN", "TsubasaVpnService", "line-2"),
                TsubasaXLogEntry("2026-01-01T00:00:03.000Z", "ERROR", "GoCore", "line-3"),
            )

        val encoded = VpnLogCodec.encode(entries, limit = 2)
        val decoded = VpnLogCodec.decode(encoded)
        assertEquals(2, decoded.size)
        assertEquals("line-2", decoded[0].message)
        assertEquals("line-3", decoded[1].message)
        assertEquals("ERROR", decoded[1].level)

        assertEquals("[]", VpnLogCodec.encode(entries, limit = 0))
        assertTrue(VpnLogCodec.decode("").isEmpty())
        assertTrue(VpnLogCodec.decode("{not-json").isEmpty())
    }

    @Test
    fun safeBinderCallTranslatesCoreAndIoExceptionsIntoIllegalStateException() {
        try {
            runSafeBinderCall {
                throw CoreBridgeException("""outbound "自动选择" is not a selector group""")
            }
            fail("Expected IllegalStateException")
        } catch (ex: IllegalStateException) {
            assertTrue(ex.message.orEmpty().contains("not a selector group"))
        }

        try {
            runSafeBinderCall {
                throw CoreBridgeUnavailableException("AAR missing")
            }
            fail("Expected IllegalStateException")
        } catch (ex: IllegalStateException) {
            assertTrue(ex.message.orEmpty().contains("AAR missing"))
        }

        try {
            runSafeBinderCall {
                throw IOException("disk error")
            }
            fail("Expected IllegalStateException")
        } catch (ex: IllegalStateException) {
            assertTrue(ex.message.orEmpty().contains("disk error"))
        }
    }

    @Test
    fun binderTranslatesSelectOutboundCoreErrorAndExposesLogs() {
        val fakeHost = FakeBinderHost()
        val binder = TsubasaVpnBinder(fakeHost)

        try {
            binder.selectOutbound("自动选择", "Tokyo")
            fail("Expected IllegalStateException from binder")
        } catch (ex: IllegalStateException) {
            assertTrue(ex.message.orEmpty().contains("not a selector group"))
        }

        val logsJson = binder.getRecentLogs(10)
        val parsed = VpnLogCodec.decode(logsJson)
        assertEquals(1, parsed.size)
        assertEquals("tunnel started", parsed.first().message)

        binder.clearLogs()
        assertTrue(VpnLogCodec.decode(binder.getRecentLogs(10)).isEmpty())

        assertEquals(
            """{"ok":true}""",
            binder.invokeControlRoute("GET", "/tsubasax/mesh/status", ""),
        )
        try {
            binder.invokeControlRoute("POST", "/tsubasax/mesh/join", """{"line":"tsubasa-join:TOP_SECRET"}""")
            fail("Expected IllegalStateException from redacted binder error")
        } catch (ex: IllegalStateException) {
            val msg = ex.message.orEmpty()
            assertTrue(msg.contains("[REDACTED]"))
            assertTrue(!msg.contains("TOP_SECRET"))
        }
    }

    private class FakeBinderHost : VpnBinderHost {
        override val broadcaster: VpnCallbackBroadcaster = VpnCallbackBroadcaster()
        private var logs =
            mutableListOf(
                TsubasaXLogEntry("2026-01-01T00:00:01.000Z", "INFO", "GoCore", "tunnel started"),
            )

        private val failingService =
            object : ManagedCoreService {
                override fun start() = Unit

                override fun close() = Unit

                override fun closeIdleConnections() = Unit

                override fun handleMemoryPressure(level: Int) = Unit

                override fun resetNetwork() = Unit

                override fun statusSnapshotJson(): String = "{}"

                override fun groupsSnapshotJson(): String = """{"groups":[]}"""

                override fun connectionsSnapshotJson(limit: Int): String = """{"connections":[]}"""

                override fun setOutboundMode(mode: String) = Unit

                override fun selectOutbound(
                    groupTag: String,
                    outboundTag: String,
                ): Unit = throw CoreBridgeException("""outbound "$groupTag" is not a selector group""")

                override fun closeConnection(id: String) = Unit

                override fun closeAllConnections() = Unit

                override fun closeMatchingConnectionsJson(requestJson: String): String = "{}"

                override fun urlTestOutbound(
                    tag: String,
                    testUrl: String,
                    timeoutMs: Int,
                ): Int = 0

                override fun urlTestGroupJson(
                    groupTag: String,
                    testUrl: String,
                    timeoutMs: Int,
                ): String = "{}"

                override fun tryRuleJson(
                    domain: String,
                    ip: String,
                    network: String,
                    process: String,
                    port: Int,
                ): String = "{}"

                override fun dnsDecisionsJson(limit: Int): String = """{"decisions":[]}"""

                override fun invokeControlRoute(
                    method: String,
                    pathAndQuery: String,
                    bodyJson: String,
                ): String {
                    if (method == "POST") {
                        throw CoreBridgeException("join rejected: tsubasa-join:TOP_SECRET")
                    }
                    return """{"ok":true}"""
                }
            }

        override fun currentSnapshot(): VpnServiceSnapshot = VpnServiceSnapshot()

        override fun activeCoreService(): ManagedCoreService = failingService

        override fun startTunnelFromFileAsync(
            configFilePath: String?,
            activeNodeName: String?,
            outboundMode: String?,
            allowLan: Boolean,
        ) = Unit

        override fun startTunnelAsync(
            configJson: String,
            activeNodeName: String,
            outboundMode: String,
            allowLan: Boolean,
        ) = Unit

        override fun stopTunnelAsync() = Unit

        override fun onOutboundModeChanged(mode: String) = Unit

        override fun onActiveNodeChanged(nodeName: String) = Unit

        override fun readProcessFootprint(): Long = 0L

        override fun getRecentLogsJson(limit: Int): String = VpnLogCodec.encode(logs, limit)

        override fun clearLogs() {
            logs.clear()
        }
    }
}
