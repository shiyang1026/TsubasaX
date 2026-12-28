package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.data.subscription.SubscriptionFetcher
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.TsubasaParsedNode
import io.github.shiyang1026.tsubasax.vpn.FallbackCoreSsotGateway
import io.github.shiyang1026.tsubasax.vpn.FallbackObservabilityGateway
import io.github.shiyang1026.tsubasax.vpn.FallbackTunnelGateway
import io.github.shiyang1026.tsubasax.vpn.VpnLifecycleState
import io.github.shiyang1026.tsubasax.vpn.VpnRuntimeBridge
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
class MainViewModelAndGuardTest {
    @Test
    fun connectionActionGuardDebouncesRapidClicksAndBlocksTransitioningStates() {
        var now = 1_000L
        val guard = ConnectionActionGuard(minIntervalMillis = 800L, clockMillis = { now })

        assertTrue(guard.tryAcquire(VpnLifecycleState.DISCONNECTED))
        assertFalse(guard.tryAcquire(VpnLifecycleState.DISCONNECTED))
        guard.release()

        now += 300L
        assertFalse(guard.tryAcquire(VpnLifecycleState.DISCONNECTED))

        now += 600L
        assertFalse(guard.tryAcquire(VpnLifecycleState.CONNECTING))
        assertFalse(guard.tryAcquire(VpnLifecycleState.DISCONNECTING))
        assertFalse(guard.tryAcquire(VpnLifecycleState.AUTHORIZING))
        assertTrue(guard.tryAcquire(VpnLifecycleState.CONNECTED))
    }

    @Test
    fun speedHistoryBufferComputesRatesAndRespectsCapacity() {
        val buffer = SpeedHistoryBuffer(capacity = 3)
        val first = buffer.recordTotals(uploadTotal = 1000L, downloadTotal = 2000L, nowMillis = 1000L)
        assertEquals(0L, first.uploadBytesPerSec)
        assertEquals(0L, first.downloadBytesPerSec)

        val second = buffer.recordTotals(uploadTotal = 3000L, downloadTotal = 6000L, nowMillis = 2000L)
        assertEquals(2000L, second.uploadBytesPerSec)
        assertEquals(4000L, second.downloadBytesPerSec)

        buffer.recordTotals(uploadTotal = 4000L, downloadTotal = 8000L, nowMillis = 3000L)
        buffer.recordTotals(uploadTotal = 5000L, downloadTotal = 10000L, nowMillis = 4000L)
        assertEquals(3, buffer.snapshot().size)
    }

    @Test
    fun uriImportConfirmationFlowParsesAndCommitsOnlyAfterUserConfirm() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val host = FakeActionHost()
            val ssot =
                object : FallbackCoreSsotGateway() {
                    override suspend fun parseTsubasaUri(uri: String): Result<TsubasaParsedNode> =
                        Result.success(
                            TsubasaParsedNode(
                                name = "SG-Edge",
                                server = "sg.example:443",
                                password = "secret",
                                transport = "udp",
                            ),
                        )

                    override suspend fun derivePsk(password: String): Result<String> = Result.success("derived-psk-hex")
                }

            val actions =
                NodeAndSubscriptionActions(
                    scope = this,
                    vpnBridge = VpnRuntimeBridge(FallbackTunnelGateway(), FallbackObservabilityGateway(), ssot),
                    subscriptionFetcher = SubscriptionFetcher(),
                    host = host,
                    ioDispatcher = dispatcher,
                )

            actions.requestUriImportConfirmation("tsubasa://secret@sg.example:443#SG-Edge")
            advanceUntilIdle()

            assertNotNull(host.state.pendingUriImport)
            assertEquals(
                "SG-Edge",
                host.state.pendingUriImport
                    ?.parsedNode
                    ?.name,
            )
            assertTrue(
                host.state.config.manualNodes
                    .isEmpty(),
            )

            actions.confirmPendingUriImport()
            advanceUntilIdle()

            assertNull(host.state.pendingUriImport)
            assertEquals(1, host.state.config.manualNodes.size)
            val saved: AppNodeInput =
                host.state.config.manualNodes
                    .first()
            assertEquals("SG-Edge", saved.name)
            assertEquals("derived-psk-hex", saved.psk)
            assertEquals("已导入节点 SG-Edge", host.lastMessage)
        }

    @Test
    fun uriImportRejectsUnsupportedScheme() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val host = FakeActionHost()
            val bridge =
                VpnRuntimeBridge(
                    FallbackTunnelGateway(),
                    FallbackObservabilityGateway(),
                    FallbackCoreSsotGateway(),
                )
            val actions =
                NodeAndSubscriptionActions(
                    scope = this,
                    vpnBridge = bridge,
                    subscriptionFetcher = SubscriptionFetcher(),
                    host = host,
                    ioDispatcher = dispatcher,
                )

            actions.requestUriImportConfirmation("http://example.com/not-tsubasa")
            advanceUntilIdle()

            assertNull(host.state.pendingUriImport)
            assertEquals("不支持的链接协议", host.lastMessage)
        }

    @Test
    fun saveManualNodeAndUriImportAllowEmptySniForLookQuicAndTls() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val host = FakeActionHost()
            val validatedInputs = mutableListOf<AppNodeInput>()
            val ssot =
                object : FallbackCoreSsotGateway() {
                    override suspend fun validateNode(node: AppNodeInput): Result<AppNodeInput> {
                        validatedInputs.add(node)
                        return Result.success(node)
                    }

                    override suspend fun parseTsubasaUri(uri: String): Result<TsubasaParsedNode> =
                        Result.success(
                            TsubasaParsedNode(
                                name = "QUIC-Auto",
                                server = "198.51.100.10:443",
                                password = "secret",
                                transport = "udp",
                                sni = null,
                                look = "quic",
                                hello = "browser",
                            ),
                        )

                    override suspend fun derivePsk(password: String): Result<String> = Result.success("psk-hex")
                }

            val actions =
                NodeAndSubscriptionActions(
                    scope = this,
                    vpnBridge = VpnRuntimeBridge(FallbackTunnelGateway(), FallbackObservabilityGateway(), ssot),
                    subscriptionFetcher = SubscriptionFetcher(),
                    host = host,
                    ioDispatcher = dispatcher,
                )

            actions.saveManualNode(
                AppNodeInput(
                    name = "TLS-Auto",
                    server = "198.51.100.11:443",
                    password = "secret",
                    transport = "faketcp",
                    sni = null,
                    look = "tls",
                ),
            )
            advanceUntilIdle()

            assertEquals(1, validatedInputs.size)
            assertEquals("tls", validatedInputs[0].look)
            assertNull(validatedInputs[0].sni)
            assertEquals(
                "TLS-Auto",
                host.state.config.manualNodes[0]
                    .name,
            )
            assertNull(
                host.state.config.manualNodes[0]
                    .sni,
            )

            actions.requestUriImportConfirmation("tsubasa://secret@198.51.100.10:443?look=quic&hello=browser#QUIC-Auto")
            advanceUntilIdle()
            assertEquals(
                "quic",
                host.state.pendingUriImport
                    ?.parsedNode
                    ?.look,
            )
            assertNull(
                host.state.pendingUriImport
                    ?.parsedNode
                    ?.sni,
            )

            actions.confirmPendingUriImport()
            advanceUntilIdle()
            assertEquals(2, host.state.config.manualNodes.size)
            val imported = host.state.config.manualNodes[1]
            assertEquals("QUIC-Auto", imported.name)
            assertEquals("quic", imported.look)
            assertEquals("browser", imported.hello)
            assertNull(imported.sni)
        }

    private class FakeActionHost : ViewModelActionHost {
        var state: MainUiState = MainUiState(configLoaded = true, config = AppConfig())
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
