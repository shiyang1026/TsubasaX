package io.github.shiyang1026.tsubasax.vpn

import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class NotificationThrottlePolicyTest {
    @Test
    fun emitsStateTransitionsImmediatelyEvenWithinThrottleWindow() {
        var nowMs = 1_000L
        val policy =
            NotificationThrottlePolicy(
                minStatsIntervalMs = 2_000L,
                elapsedRealtimeMs = { nowMs },
                isScreenInteractive = { true },
            )

        assertTrue(policy.shouldEmit(NotificationUpdate(state = VpnTunnelState.CONNECTING, activeNodeName = "Tokyo")))
        nowMs += 200L
        assertTrue(policy.shouldEmit(NotificationUpdate(state = VpnTunnelState.CONNECTED, activeNodeName = "Tokyo")))
        nowMs += 100L
        assertTrue(policy.shouldEmit(NotificationUpdate(state = VpnTunnelState.CONNECTED, activeNodeName = "Osaka")))
        nowMs += 100L
        assertTrue(
            policy.shouldEmit(NotificationUpdate(state = VpnTunnelState.DISCONNECTING, activeNodeName = "Osaka")),
        )
    }

    @Test
    fun throttlesStatsUpdatesBelowTwoSecondsAndEmitsAfterWindow() {
        var nowMs = 5_000L
        val policy =
            NotificationThrottlePolicy(
                minStatsIntervalMs = 2_000L,
                elapsedRealtimeMs = { nowMs },
                isScreenInteractive = { true },
            )

        assertTrue(
            policy.shouldEmit(
                NotificationUpdate(
                    state = VpnTunnelState.CONNECTED,
                    activeNodeName = "Tokyo",
                    uploadSpeedBps = 100L,
                    downloadSpeedBps = 200L,
                ),
            ),
        )

        nowMs += 1_999L
        assertFalse(
            policy.shouldEmit(
                NotificationUpdate(
                    state = VpnTunnelState.CONNECTED,
                    activeNodeName = "Tokyo",
                    uploadSpeedBps = 500L,
                    downloadSpeedBps = 900L,
                ),
            ),
        )

        nowMs += 1L
        assertTrue(
            policy.shouldEmit(
                NotificationUpdate(
                    state = VpnTunnelState.CONNECTED,
                    activeNodeName = "Tokyo",
                    uploadSpeedBps = 500L,
                    downloadSpeedBps = 900L,
                ),
            ),
        )

        nowMs += 3_000L
        assertFalse(
            policy.shouldEmit(
                NotificationUpdate(
                    state = VpnTunnelState.CONNECTED,
                    activeNodeName = "Tokyo",
                    uploadSpeedBps = 500L,
                    downloadSpeedBps = 900L,
                ),
            ),
        )
    }

    @Test
    fun suppressesStatsUpdatesWhenScreenIsOffButAllowsStateChanges() {
        var nowMs = 10_000L
        var interactive = true
        val policy =
            NotificationThrottlePolicy(
                minStatsIntervalMs = 2_000L,
                elapsedRealtimeMs = { nowMs },
                isScreenInteractive = { interactive },
            )

        assertTrue(policy.shouldEmit(NotificationUpdate(state = VpnTunnelState.CONNECTED, activeNodeName = "Tokyo")))

        interactive = false
        nowMs += 5_000L
        assertFalse(
            policy.shouldEmit(
                NotificationUpdate(
                    state = VpnTunnelState.CONNECTED,
                    activeNodeName = "Tokyo",
                    uploadSpeedBps = 1_024L,
                    downloadSpeedBps = 4_096L,
                ),
            ),
        )

        assertTrue(
            policy.shouldEmit(
                NotificationUpdate(
                    state = VpnTunnelState.DISCONNECTED,
                    activeNodeName = "Tokyo",
                ),
            ),
        )

        policy.reset()
        assertTrue(
            policy.shouldEmit(
                NotificationUpdate(
                    state = VpnTunnelState.DISCONNECTED,
                    activeNodeName = "Tokyo",
                ),
            ),
        )
    }
}
