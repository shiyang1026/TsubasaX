package io.github.shiyang1026.tsubasax.vpn

import android.content.ComponentCallbacks2
import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreMemoryPressure
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File

class VpnStateMachineAndStoreTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun enforcesValidLifecycleTransitionsAndTelemetryUpdates() {
        var clock = 1_700_000_000_000L
        val machine = VpnStateMachine(clockEpochMs = { clock })

        assertEquals(VpnTunnelState.DISCONNECTED, machine.snapshot().state)

        val connecting =
            machine.beginConnecting(
                activeNodeName = "Tokyo",
                outboundMode = TsubasaConstants.OUTBOUND_MODE_RULE,
            )
        assertEquals(VpnTunnelState.CONNECTING, connecting.state)
        assertEquals("Tokyo", connecting.activeNodeName)

        clock += 500L
        val connected = machine.markConnected()
        assertEquals(VpnTunnelState.CONNECTED, connected.state)
        assertEquals(clock, connected.connectedSinceEpochMs)

        val telemetry =
            machine.updateTelemetry(
                statusSnapshot =
                    StatusSnapshot(
                        mode = TsubasaConstants.OUTBOUND_MODE_GLOBAL,
                        uploadTotal = 1024L,
                        downloadTotal = 2048L,
                        selectedDefault = "Osaka",
                    ),
                uploadSpeedBps = 256L,
                downloadSpeedBps = 512L,
            )
        assertEquals("Osaka", telemetry.activeNodeName)
        assertEquals(TsubasaConstants.OUTBOUND_MODE_GLOBAL, telemetry.outboundMode)
        assertEquals(256L, telemetry.uploadSpeedBps)
        assertEquals(512L, telemetry.downloadSpeedBps)

        val disconnecting = machine.beginDisconnecting()
        assertEquals(VpnTunnelState.DISCONNECTING, disconnecting.state)
        assertEquals(0L, disconnecting.uploadSpeedBps)

        val disconnected = machine.markDisconnected()
        assertEquals(VpnTunnelState.DISCONNECTED, disconnected.state)
        assertEquals(0L, disconnected.connectedSinceEpochMs)
        assertNull(disconnected.statusSnapshot)
    }

    @Test(expected = IllegalStateException::class)
    fun rejectsConnectedTransitionFromDisconnected() {
        val machine = VpnStateMachine()
        machine.markConnected()
    }

    @Test
    fun errorStatePreservesLastErrorAndClearsOnReconnect() {
        val machine = VpnStateMachine()
        machine.beginConnecting("Tokyo", TsubasaConstants.OUTBOUND_MODE_RULE)
        val errored = machine.markDisconnected("tun open failed")
        assertEquals(VpnTunnelState.ERROR, errored.state)
        assertEquals("tun open failed", errored.lastError)

        val retry = machine.beginConnecting("Tokyo", TsubasaConstants.OUTBOUND_MODE_RULE)
        assertEquals(VpnTunnelState.CONNECTING, retry.state)
        assertNull(retry.lastError)
    }

    @Test
    @Suppress("DEPRECATION")
    fun mapsTrimMemoryLevelsToCorePressureLevels() {
        assertEquals(
            CoreMemoryPressure.CRITICAL,
            VpnMemoryPressureMapper.toCorePressureLevel(ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL),
        )
        assertEquals(
            CoreMemoryPressure.CRITICAL,
            VpnMemoryPressureMapper.toCorePressureLevel(ComponentCallbacks2.TRIM_MEMORY_COMPLETE),
        )
        assertEquals(
            CoreMemoryPressure.WARNING,
            VpnMemoryPressureMapper.toCorePressureLevel(ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW),
        )
        assertEquals(
            CoreMemoryPressure.WARNING,
            VpnMemoryPressureMapper.toCorePressureLevel(ComponentCallbacks2.TRIM_MEMORY_BACKGROUND),
        )
        assertNull(VpnMemoryPressureMapper.toCorePressureLevel(999))
    }

    @Test
    fun runtimeConfigStoreEncryptsAtRestRemovesLegacyPlaintextAndRejectsTamperOrTraversal() {
        val runtimeDir = File(tempFolder.root, "runtime")
        runtimeDir.mkdirs()
        val legacyPlain = File(runtimeDir, "active-profile.json")
        legacyPlain.writeText("""{"config_json":"old-plaintext"}""")

        val sharedCipher = AesGcmRuntimeCipher.inMemoryForTesting()
        val writerStore = RuntimeConfigStore(runtimeDir, sharedCipher)
        val readerStore = RuntimeConfigStore(runtimeDir, sharedCipher)
        assertFalse(writerStore.hasLaunchConfig())

        val secretPsk = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef"
        val secretPassword = "super-secret-password-999"
        val written =
            writerStore.writeLaunchConfig(
                RuntimeLaunchConfig(
                    configJson = """{"outbounds":[{"psk":"$secretPsk","password":"$secretPassword"}]}""",
                    activeNodeName = "Tokyo",
                    outboundMode = TsubasaConstants.OUTBOUND_MODE_RULE,
                    allowLan = true,
                    savedAtEpochMs = 123456L,
                ),
            )
        assertTrue(writerStore.hasLaunchConfig())
        assertEquals("active-profile.enc", written.name)
        assertFalse(legacyPlain.exists())

        val rawDiskText = written.readBytes().toString(Charsets.ISO_8859_1)
        assertFalse(rawDiskText.contains(secretPsk))
        assertFalse(rawDiskText.contains(secretPassword))
        assertFalse(rawDiskText.contains("Tokyo"))

        val loaded = readerStore.readLaunchConfig(written.absolutePath)
        assertNotNull(loaded)
        assertEquals("Tokyo", loaded?.activeNodeName)
        assertEquals(true, loaded?.allowLan)
        assertTrue(loaded?.configJson.orEmpty().contains(secretPsk))

        val outsideFile = File(tempFolder.root, "escape.enc")
        outsideFile.writeBytes(byteArrayOf(1, 2, 3, 4))
        val safeLoaded = readerStore.readLaunchConfig(outsideFile.absolutePath)
        assertEquals("Tokyo", safeLoaded?.activeNodeName)

        val tampered = written.readBytes()
        tampered[tampered.lastIndex] = (tampered[tampered.lastIndex].toInt() xor 0xFF).toByte()
        written.writeBytes(tampered)
        assertNull(readerStore.readLaunchConfig(written.absolutePath))

        writerStore.writeStateMarker(
            RuntimeStateMarker(
                stateCode = VpnTunnelState.CONNECTED.code,
                activeNodeName = "Tokyo",
                outboundMode = TsubasaConstants.OUTBOUND_MODE_GLOBAL,
                connectedSinceEpochMs = 999L,
                processId = 43210,
            ),
        )
        val marker = readerStore.readStateMarker()
        assertEquals(VpnTunnelState.CONNECTED.code, marker.stateCode)
        assertEquals("Tokyo", marker.activeNodeName)
        assertEquals(TsubasaConstants.OUTBOUND_MODE_GLOBAL, marker.outboundMode)
        assertEquals(43210, marker.processId)
    }
}
