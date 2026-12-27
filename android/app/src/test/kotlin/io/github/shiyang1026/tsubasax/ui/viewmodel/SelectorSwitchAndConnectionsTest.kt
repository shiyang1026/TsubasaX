package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.data.subscription.SubscriptionFetcher
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.ConnectionSnapshotItem
import io.github.shiyang1026.tsubasax.model.ConnectionsSnapshot
import io.github.shiyang1026.tsubasax.model.GroupInfo
import io.github.shiyang1026.tsubasax.model.GroupsSnapshot
import io.github.shiyang1026.tsubasax.model.SelectorSwitchResult
import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import io.github.shiyang1026.tsubasax.ui.observability.filterConnections
import io.github.shiyang1026.tsubasax.vpn.FallbackCoreSsotGateway
import io.github.shiyang1026.tsubasax.vpn.FallbackObservabilityGateway
import io.github.shiyang1026.tsubasax.vpn.FallbackTunnelGateway
import io.github.shiyang1026.tsubasax.vpn.SelectorSwitchClient
import io.github.shiyang1026.tsubasax.vpn.VpnLifecycleState
import io.github.shiyang1026.tsubasax.vpn.VpnRuntimeBridge
import io.github.shiyang1026.tsubasax.vpn.VpnRuntimeStatus
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.StandardTestDispatcher
import kotlinx.coroutines.test.advanceUntilIdle
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

@OptIn(ExperimentalCoroutinesApi::class)
class SelectorSwitchAndConnectionsTest {
    @Test
    fun selectorSwitchClientCommitsPrewarmAndFallsBackOn404OrUnsupportedAar() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            var legacyCalls = 0
            val mbbClient =
                SelectorSwitchClient(
                    invokeRoute = { method, path, _ ->
                        assertEquals("POST", method)
                        assertEquals(TsubasaConstants.SELECTOR_SWITCH_ROUTE, path)
                        """{"group":"默认出口","previous":"HK-1","target":"JP-1","switched":true,"prewarmed":true}"""
                    },
                    legacySelectOutbound = { _, _ -> legacyCalls += 1 },
                    ioDispatcher = dispatcher,
                )

            val committed = mbbClient.switchOutbound("默认出口", "JP-1").getOrThrow()
            assertTrue(committed.switched)
            assertTrue(committed.prewarmed)
            assertEquals("HK-1", committed.previous)
            assertEquals(0, legacyCalls)

            val fallbackRecorded = mutableListOf<Pair<String, String>>()
            val legacy404Msg =
                "control route POST \"/tsubasax/selector/switch\" failed with status 404: 404 page not found"
            val legacy404Client =
                SelectorSwitchClient(
                    invokeRoute = { _, _, _ -> throw IllegalStateException(legacy404Msg) },
                    legacySelectOutbound = { group, target -> fallbackRecorded.add(group to target) },
                    ioDispatcher = dispatcher,
                )

            val fallbackRes = legacy404Client.switchOutbound("默认出口", "SG-1").getOrThrow()
            assertTrue(fallbackRes.switched)
            assertFalse(fallbackRes.prewarmed)
            assertEquals("legacy_fallback", fallbackRes.reason)
            assertEquals(listOf("默认出口" to "SG-1"), fallbackRecorded)

            val missingGroupMsg =
                "control route POST \"/tsubasax/selector/switch\" failed with status 404: outbound group not found"
            val missingGroupClient =
                SelectorSwitchClient(
                    invokeRoute = { _, _, _ -> throw IllegalStateException(missingGroupMsg) },
                    legacySelectOutbound = { _, _ -> legacyCalls += 1 },
                    ioDispatcher = dispatcher,
                )
            val missingErr = missingGroupClient.switchOutbound("不存在", "SG-1").exceptionOrNull()
            assertNotNull(missingErr)
            assertEquals(0, legacyCalls)
        }

    @Test
    fun selectorSwitchClientPreservesPrewarmFailureWithoutFallbackAndRedactsErrors() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            var legacyCalled = false
            val unreachableJson =
                """{"group":"默认出口","previous":"HK-1","target":"Dead-Node","switched":false,"reason":"timeout"}"""
            val unreachableClient =
                SelectorSwitchClient(
                    invokeRoute = { _, _, _ -> unreachableJson },
                    legacySelectOutbound = { _, _ -> legacyCalled = true },
                    ioDispatcher = dispatcher,
                )

            val res = unreachableClient.switchOutbound("默认出口", "Dead-Node").getOrThrow()
            assertFalse(res.switched)
            assertEquals("HK-1", res.previous)
            assertEquals("timeout", res.reason)
            assertFalse(legacyCalled)

            val secretErrClient =
                SelectorSwitchClient(
                    invokeRoute = { _, _, _ ->
                        throw IllegalStateException("dial tsubasa://TOPSECRET@edge.example:443 failed")
                    },
                    legacySelectOutbound = { _, _ -> },
                    ioDispatcher = dispatcher,
                )
            val err = secretErrClient.switchOutbound("默认出口", "Edge").exceptionOrNull()
            assertNotNull(err)
            assertFalse(err!!.message.orEmpty().contains("TOPSECRET"))
            assertTrue(err.message.orEmpty().contains("[REDACTED]"))
        }

    @Test
    fun connectedSelectGroupMemberPreservesCurrentNodeOnPrewarmFailureAndCommitsOnForce() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val host =
                FakeSwitchActionHost(
                    initialConfig = AppConfig(selectedMembers = mapOf(TsubasaConstants.GROUP_DEFAULT to "HK-1")),
                    connected = true,
                )
            val forceFlags = mutableListOf<Boolean>()
            val fakeTunnel =
                object : FallbackTunnelGateway() {
                    override suspend fun switchSelectorOutbound(
                        groupTag: String,
                        outboundTag: String,
                        prewarm: Boolean,
                        force: Boolean,
                        timeoutMs: Int,
                    ): Result<SelectorSwitchResult> {
                        forceFlags.add(force)
                        return Result.success(
                            SelectorSwitchResult(
                                group = groupTag,
                                previous = "HK-1",
                                target = outboundTag,
                                switched = force,
                                forced = force,
                                reason = if (force) "" else "handshake timeout",
                            ),
                        )
                    }
                }
            val fakeObs =
                object : FallbackObservabilityGateway() {
                    override suspend fun fetchGroupsSnapshot(): Result<GroupsSnapshot> =
                        Result.success(
                            GroupsSnapshot(
                                groups = listOf(GroupInfo(tag = TsubasaConstants.GROUP_DEFAULT, now = "JP-Unstable")),
                            ),
                        )
                }

            val actions =
                NodeAndSubscriptionActions(
                    scope = this,
                    vpnBridge = VpnRuntimeBridge(fakeTunnel, fakeObs, FallbackCoreSsotGateway()),
                    subscriptionFetcher = SubscriptionFetcher(),
                    host = host,
                    ioDispatcher = dispatcher,
                )

            actions.selectGroupMember(TsubasaConstants.GROUP_DEFAULT, "JP-Unstable")
            advanceUntilIdle()

            assertEquals(listOf(false), forceFlags)
            assertEquals("HK-1", host.state.config.selectedMembers[TsubasaConstants.GROUP_DEFAULT])
            assertEquals("目标节点暂不可达，已保持当前连接", host.lastMessage)
            assertNotNull(host.state.pendingForceSwitch)
            assertEquals("JP-Unstable", host.state.pendingForceSwitch?.target)
            assertEquals("HK-1", host.state.pendingForceSwitch?.previousTarget)

            actions.confirmPendingForceSwitch()
            advanceUntilIdle()

            assertEquals(listOf(false, true), forceFlags)
            assertNull(host.state.pendingForceSwitch)
            assertEquals("JP-Unstable", host.state.config.selectedMembers[TsubasaConstants.GROUP_DEFAULT])
            assertEquals("已强制切换至 JP-Unstable", host.lastMessage)
            assertEquals(
                "JP-Unstable",
                host.state.groupsSnapshot.groups
                    .first()
                    .now,
            )
        }

    @Test
    fun connectionGroupActionsClosesDeduplicatedIdsAndFilterMatchesProcessName() =
        runTest {
            val closedIds = mutableListOf<String>()
            val host = FakeSwitchActionHost(initialConfig = AppConfig(), connected = true)
            val fakeObs =
                object : FallbackObservabilityGateway() {
                    override suspend fun closeConnection(connectionId: String): Result<Unit> {
                        closedIds.add(connectionId)
                        return if (connectionId == "c2") {
                            Result.failure(IllegalStateException("already closed"))
                        } else {
                            Result.success(Unit)
                        }
                    }

                    override suspend fun fetchConnectionsSnapshot(limit: Int): Result<ConnectionsSnapshot> =
                        Result.success(ConnectionsSnapshot(totalCount = 0, connections = emptyList()))
                }
            val groupActions =
                ConnectionGroupActions(
                    scope = this,
                    observability = fakeObs,
                    host = host,
                )

            groupActions.closeGroup("Chrome", listOf("c1", "c1", "c2", " "))
            advanceUntilIdle()

            assertEquals(listOf("c1", "c2"), closedIds)
            assertEquals("已断开 Chrome 的 1/2 条连接", host.lastMessage)

            val filtered =
                filterConnections(
                    connections =
                        listOf(
                            ConnectionSnapshotItem(id = "1", processName = "org.mozilla.firefox", host = "a.test"),
                            ConnectionSnapshotItem(id = "2", process = "com.android.chrome", host = "b.test"),
                        ),
                    query = "firefox",
                    filter = ConnectionFilter.ALL,
                )
            assertEquals(listOf("1"), filtered.map { it.id })

            val badSnapshot =
                TsubasaJson.codec.decodeFromString<StatusSnapshot>(
                    """{"mode":"rule","plugins":{"tsubasa":12345}}""",
                )
            val monitor = TelemetryDecodeMonitor()
            monitor.inspect(badSnapshot)
            monitor.inspect(badSnapshot)
        }

    private class FakeSwitchActionHost(
        initialConfig: AppConfig,
        connected: Boolean,
    ) : ViewModelActionHost {
        var state: MainUiState =
            MainUiState(
                configLoaded = true,
                config = initialConfig,
                runtimeStatus =
                    VpnRuntimeStatus(
                        state = if (connected) VpnLifecycleState.CONNECTED else VpnLifecycleState.DISCONNECTED,
                    ),
            )
        var lastMessage: String? = null

        override fun currentState(): MainUiState = state

        override fun updateState(transform: (MainUiState) -> MainUiState) {
            state = transform(state)
        }

        override suspend fun mutateConfig(
            reloadIfConnected: Boolean,
            transform: (AppConfig) -> AppConfig,
        ): AppConfig {
            val next = transform(state.config)
            state = state.copy(config = next)
            return next
        }

        override suspend fun clearAllConfig() {
            state = state.copy(config = AppConfig())
        }

        override fun showMessage(message: String) {
            lastMessage = message
        }
    }
}
