package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppMeshExitInput
import io.github.shiyang1026.tsubasax.model.ConnectionsSnapshot
import io.github.shiyang1026.tsubasax.model.GroupInfo
import io.github.shiyang1026.tsubasax.model.GroupsSnapshot
import io.github.shiyang1026.tsubasax.model.MeshChangeRequest
import io.github.shiyang1026.tsubasax.model.MeshConfig
import io.github.shiyang1026.tsubasax.model.MeshCreateRequest
import io.github.shiyang1026.tsubasax.model.MeshCreateResponse
import io.github.shiyang1026.tsubasax.model.MeshInviteRequest
import io.github.shiyang1026.tsubasax.model.MeshInviteResponse
import io.github.shiyang1026.tsubasax.model.MeshJoinRequest
import io.github.shiyang1026.tsubasax.model.MeshJoinResponse
import io.github.shiyang1026.tsubasax.model.MeshLeaveRequest
import io.github.shiyang1026.tsubasax.model.MeshNetworkView
import io.github.shiyang1026.tsubasax.model.MeshNodeNameValidator
import io.github.shiyang1026.tsubasax.model.MeshPeerLink
import io.github.shiyang1026.tsubasax.model.MeshPeerNode
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerFlow
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerObservation
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerUser
import io.github.shiyang1026.tsubasax.model.MeshRemoteStatus
import io.github.shiyang1026.tsubasax.model.MeshRemoteSwitchResult
import io.github.shiyang1026.tsubasax.model.MeshRevokeRequest
import io.github.shiyang1026.tsubasax.model.MeshShareRequest
import io.github.shiyang1026.tsubasax.model.MeshStatusResponse
import io.github.shiyang1026.tsubasax.ui.machines.SelectedMeshMachine
import io.github.shiyang1026.tsubasax.ui.machines.buildServerJoinGuideCommand
import io.github.shiyang1026.tsubasax.ui.machines.defaultAndroidMeshName
import io.github.shiyang1026.tsubasax.ui.machines.formatPeerLinkTrailing
import io.github.shiyang1026.tsubasax.ui.machines.formatPeerSupportingLine
import io.github.shiyang1026.tsubasax.ui.machines.resolveJoinDeviceName
import io.github.shiyang1026.tsubasax.ui.machines.resolveLiveSelectedMachine
import io.github.shiyang1026.tsubasax.vpn.FallbackCoreSsotGateway
import io.github.shiyang1026.tsubasax.vpn.FallbackMeshControlGateway
import io.github.shiyang1026.tsubasax.vpn.FallbackObservabilityGateway
import io.github.shiyang1026.tsubasax.vpn.FallbackTunnelGateway
import io.github.shiyang1026.tsubasax.vpn.MeshApiErrorCode
import io.github.shiyang1026.tsubasax.vpn.MeshApiException
import io.github.shiyang1026.tsubasax.vpn.MeshControlClient
import io.github.shiyang1026.tsubasax.vpn.MeshRemoteManageDisabledException
import io.github.shiyang1026.tsubasax.vpn.MeshRemoteNotFoundException
import io.github.shiyang1026.tsubasax.vpn.MeshRemoteSwitchRolledBackException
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
import java.io.IOException

@OptIn(ExperimentalCoroutinesApi::class)
class MeshActionsAndClientTest {
    @Test
    fun pureMeshStatePermitsStartAndFormatsRowLabels() {
        val state =
            MainUiState(
                configLoaded = true,
                config = AppConfig(mesh = MeshConfig(enabled = true)),
            )
        assertFalse(state.hasActiveNodes)
        assertTrue(state.isMeshOnlyMode)
        assertTrue(state.canStartTunnel)

        assertEquals("本机", formatPeerLinkTrailing(isSelf = true, link = null))
        assertEquals("离线", formatPeerLinkTrailing(isSelf = false, link = null))
        assertEquals(
            "18 ms · 直连",
            formatPeerLinkTrailing(isSelf = false, link = MeshPeerLink(rttMs = 18.2, via = false)),
        )
        assertEquals(
            "42 ms · 经 hk 中转",
            formatPeerLinkTrailing(isSelf = false, link = MeshPeerLink(rttMs = 41.7, via = true, by = "hk")),
        )
        val exitNode = MeshPeerNode(name = "tokyo", inside = "10.1.2.4", can = "open,exit")
        assertEquals("10.1.2.4 · 可用作出口", formatPeerSupportingLine(exitNode, isSelf = false, isShare = false))
    }

    @Test
    fun meshControlClientRoutesAllNineEndpointsAndRedactsSecretsInErrors() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val calls = ArrayList<Triple<String, String, String>>()
            val client =
                MeshControlClient(
                    invokeRoute = { method, path, body ->
                        calls.add(Triple(method, path, body))
                        when {
                            path == "/tsubasax/mesh/status" -> """{"configured":true,"running":true}"""
                            path == "/tsubasax/mesh/create" ->
                                """{"owner_key":"tsubasa-owner:KEY1","network":"net-1","name":"pixel","self":"id-1"}"""
                            path == "/tsubasax/mesh/join" -> """{"kind":"primary","id":"primary","name":"pixel"}"""
                            path == "/tsubasax/mesh/invite" -> """{"line":"tsubasa-join:INV1"}"""
                            path == "/tsubasax/mesh/share" -> """{"line":"tsubasa-share:SHR1"}"""
                            path == "/tsubasax/mesh/change" -> """{"ok":true}"""
                            path == "/tsubasax/mesh/revoke" -> """{"ok":true,"with":[]}"""
                            path == "/tsubasax/mesh/leave" -> """{"ok":true,"id":"primary"}"""
                            path.startsWith("/tsubasax/mesh/nodes/") -> """{"node":"my nas","things":[{"port":8096}]}"""
                            else -> """{"error":"unexpected"}"""
                        }
                    },
                    ioDispatcher = dispatcher,
                )

            assertTrue(client.fetchStatus().getOrThrow().running)
            assertEquals("pixel", client.createNetwork(MeshCreateRequest(name = "pixel")).getOrThrow().name)
            assertEquals("primary", client.join(MeshJoinRequest(line = "tsubasa-join:ABC")).getOrThrow().kind)
            assertTrue(
                client
                    .invite(MeshInviteRequest(can = "own"))
                    .getOrThrow()
                    .line
                    .startsWith("tsubasa-join:"),
            )
            assertTrue(
                client
                    .share(MeshShareRequest(targets = listOf("nas:8096")))
                    .getOrThrow()
                    .line
                    .startsWith("tsubasa-share:"),
            )
            assertTrue(client.changeNode(MeshChangeRequest(who = "id-1", name = "phone")).isSuccess)
            assertTrue(client.revoke(MeshRevokeRequest(who = "id-2")).getOrThrow().ok)
            assertTrue(client.leave(MeshLeaveRequest(id = "primary")).getOrThrow().ok)
            assertEquals(
                8096,
                client
                    .fetchNodeThings("my nas", "primary")
                    .getOrThrow()
                    .things[0]
                    .port,
            )

            assertEquals(9, calls.size)
            assertEquals("/tsubasax/mesh/nodes/my%20nas/things?network=primary", calls.last().second)

            val errorClient =
                MeshControlClient(
                    invokeRoute = { _, _, _ ->
                        throw IllegalStateException("bad code tsubasa-join:LEAKED_JOIN_TOKEN")
                    },
                    ioDispatcher = dispatcher,
                )
            val errMsg = errorClient.join(MeshJoinRequest(line = "tsubasa-join:LEAKED_JOIN_TOKEN")).exceptionOrNull()
            assertNotNull(errMsg)
            assertFalse(errMsg!!.message.orEmpty().contains("LEAKED_JOIN_TOKEN"))
            assertTrue(errMsg.message.orEmpty().contains("[REDACTED]"))
        }

    @Test
    fun meshActionsCreateJoinAndExitMutationsUpdateState() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val host = FakeMeshActionHost()
            val fakeMesh =
                object : FallbackMeshControlGateway() {
                    override suspend fun fetchStatus(): Result<MeshStatusResponse> =
                        Result.success(MeshStatusResponse(configured = true, running = true))

                    override suspend fun createNetwork(request: MeshCreateRequest): Result<MeshCreateResponse> =
                        Result.success(
                            MeshCreateResponse(
                                ownerKey = "tsubasa-owner:ONCE",
                                network = "net-1",
                                name = request.name ?: "android",
                                self = "self-1",
                            ),
                        )

                    override suspend fun join(request: MeshJoinRequest): Result<MeshJoinResponse> =
                        Result.success(MeshJoinResponse(kind = "share", id = "s-1", name = "guest"))
                }
            val actions =
                MeshActions(
                    scope = this,
                    vpnBridge =
                        VpnRuntimeBridge(
                            tunnel = FallbackTunnelGateway(),
                            observability = FallbackObservabilityGateway(),
                            ssot = FallbackCoreSsotGateway(),
                            mesh = fakeMesh,
                        ),
                    host = host,
                    ioDispatcher = dispatcher,
                )

            actions.createNetwork(deviceName = "pixel")
            advanceUntilIdle()
            assertEquals("tsubasa-owner:ONCE", host.state.pendingOwnerKeyReveal?.ownerKey)
            actions.dismissOwnerKeyReveal()
            assertEquals(null, host.state.pendingOwnerKeyReveal)

            actions.addMeshExit(exitNode = "tokyo", viaNode = "hk")
            advanceUntilIdle()
            assertEquals(1, host.state.config.mesh.exits.size)
            assertEquals(
                AppMeshExitInput(tag = "mesh-hk-tokyo", exitNode = "tokyo", viaNode = "hk", enabled = true),
                host.state.config.mesh.exits[0],
            )

            actions.toggleMeshExit("mesh-hk-tokyo", enabled = false)
            advanceUntilIdle()
            assertEquals(
                false,
                host.state.config.mesh.exits[0]
                    .enabled,
            )

            actions.removeMeshExit("mesh-hk-tokyo")
            advanceUntilIdle()
            assertTrue(
                host.state.config.mesh.exits
                    .isEmpty(),
            )
        }

    @Test
    fun meshControlClientRoutesRemoteEndpointsHandles403AndRedactsErrors() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val calls = ArrayList<Triple<String, String, String>>()
            val client =
                MeshControlClient(
                    invokeRoute = { method, path, body ->
                        calls.add(Triple(method, path, body))
                        when {
                            path.endsWith("/status?network=primary") ->
                                """{"configured":true,"running":true,"allow_remote_manage":true,""" +
                                    """"active_connections":4,"version":"0.2.0"}"""
                            path.endsWith("/proxies?network=primary") ->
                                """{"groups":[{"tag":"默认出口","type":"selector","now":"jp-1","all":["jp-1","sg-1"]}]}"""
                            path.endsWith("/connections?network=primary") ->
                                """{"total_count":4,"upload_total":100,"download_total":200,"connections":[]}"""
                            path.endsWith("/switch?network=primary") ->
                                """{"switched":true,"confirmed":true,"commit_id":"cm-1",""" +
                                    """"group":"默认出口","previous":"jp-1","target":"sg-1"}"""
                            else -> """{"error":"unexpected"}"""
                        }
                    },
                    ioDispatcher = dispatcher,
                )

            assertEquals(4, client.getRemoteStatus("home pc", "primary").getOrThrow().activeConnections)
            assertEquals(
                "jp-1",
                client
                    .getRemoteProxies("home pc", "primary")
                    .getOrThrow()
                    .groups[0]
                    .now,
            )
            assertEquals(200L, client.getRemoteConnections("home pc", "primary").getOrThrow().downloadTotal)
            val switched = client.switchRemoteOutbound("home pc", "默认出口", "sg-1", "primary").getOrThrow()
            assertTrue(switched.switched && switched.confirmed)
            assertEquals("/tsubasax/mesh/remote/home%20pc/switch?network=primary", calls.last().second)

            val forbiddenClient =
                MeshControlClient(
                    invokeRoute = { _, _, _ ->
                        throw IllegalStateException(
                            "control route GET \"/tsubasax/mesh/remote/pc/status\" failed with status 403: " +
                                "remote management is disabled on this device",
                        )
                    },
                    ioDispatcher = dispatcher,
                )
            val forbiddenErr = forbiddenClient.getRemoteStatus("pc").exceptionOrNull()
            assertTrue(forbiddenErr is MeshRemoteManageDisabledException)
            assertEquals("对方未开启远程管理", forbiddenErr?.message)

            val secretErrClient =
                MeshControlClient(
                    invokeRoute = { _, _, _ ->
                        throw IllegalStateException("remote failed with txlan_SECRET99887766")
                    },
                    ioDispatcher = dispatcher,
                )
            val redactedErr = secretErrClient.switchRemoteOutbound("pc", "默认出口", "sg-1").exceptionOrNull()
            assertNotNull(redactedErr)
            assertFalse(redactedErr!!.message.orEmpty().contains("SECRET99887766"))
            assertTrue(redactedErr.message.orEmpty().contains("txlan_[REDACTED]"))
        }

    @Test
    fun meshRemoteActionsHandles403AndPreservesStateOnRollbackFailure() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val host = FakeMeshActionHost()
            val fakeMesh = FakeRemoteMeshGateway()
            val actions =
                MeshActions(
                    scope = this,
                    vpnBridge =
                        VpnRuntimeBridge(
                            tunnel = FallbackTunnelGateway(),
                            observability = FallbackObservabilityGateway(),
                            ssot = FallbackCoreSsotGateway(),
                            mesh = fakeMesh,
                        ),
                    host = host,
                    ioDispatcher = dispatcher,
                )

            actions.remote.loadRemoteSnapshot("locked-pc")
            advanceUntilIdle()
            assertTrue(host.state.remoteMachinesByName["locked-pc"]?.remoteManageDisabled == true)
            assertFalse(fakeMesh.proxiesCalled)

            actions.remote.loadRemoteSnapshot("home-pc")
            advanceUntilIdle()
            val loaded = host.state.remoteMachinesByName["home-pc"]
            assertNotNull(loaded)
            assertEquals(3, loaded!!.status?.activeConnections)
            assertEquals("jp-1", loaded.groups.first().now)

            fakeMesh.failNextSwitch = true
            actions.remote.switchRemoteOutbound("home-pc", "默认出口", "sg-1")
            advanceUntilIdle()
            val afterRollback = host.state.remoteMachinesByName["home-pc"]!!
            assertFalse(afterRollback.isSwitching)
            assertEquals("jp-1", afterRollback.groups.first().now)
            assertTrue(afterRollback.error.orEmpty().contains("automatic rollback"))
            assertTrue(host.lastMessage.orEmpty().contains("自动回滚"))
        }

    @Test
    fun meshControlClientProbesServerUsersFlowsAndDetectsRolledBack502() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val serverClient =
                MeshControlClient(
                    invokeRoute = { _, path, _ ->
                        when {
                            path.endsWith("/status") ->
                                error("control route GET failed with status 404: 404 page not found")
                            path.endsWith("/v1/users") ->
                                """[{"name":"alice","sessions":1,"flows":2,""" +
                                    """"bytes_from_client":120,"bytes_to_client":480}]"""
                            path.endsWith("/v1/flows") ->
                                """[{"user":"alice","kind":"tcp","to":"example.com:443"},""" +
                                    """{"user":"alice","kind":"udp","to":"1.1.1.1:53"}]"""
                            path.endsWith("/switch") ->
                                """{"error":"confirm failed","rolled_back":true}"""
                            else -> """{"error":"unexpected"}"""
                        }
                    },
                    ioDispatcher = dispatcher,
                )

            val statusErr = serverClient.getRemoteStatus("linux-edge").exceptionOrNull()
            assertTrue(statusErr is MeshRemoteNotFoundException)

            val obs = serverClient.getRemoteServerObservation("linux-edge").getOrThrow()
            assertEquals(1, obs.userCount)
            assertEquals(2, obs.activeFlowCount)
            assertTrue(obs.flowsSupported)

            val switchErr = serverClient.switchRemoteOutbound("linux-edge", "默认出口", "sg-1").exceptionOrNull()
            assertTrue(switchErr is MeshRemoteSwitchRolledBackException)
        }

    @Test
    fun meshRemoteActionsFallsBackToServerObservationOn404Status() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val host = FakeMeshActionHost()
            val fakeMesh = FakeRemoteMeshGateway()
            val actions =
                MeshActions(
                    scope = this,
                    vpnBridge =
                        VpnRuntimeBridge(
                            tunnel = FallbackTunnelGateway(),
                            observability = FallbackObservabilityGateway(),
                            ssot = FallbackCoreSsotGateway(),
                            mesh = fakeMesh,
                        ),
                    host = host,
                    ioDispatcher = dispatcher,
                )

            actions.remote.loadRemoteSnapshot("linux-edge")
            advanceUntilIdle()
            val snap = host.state.remoteMachinesByName["linux-edge"]
            assertNotNull(snap)
            assertNull(snap!!.status)
            assertNull(snap.error)
            assertFalse(snap.remoteManageDisabled)
            assertNotNull(snap.serverObservation)
            assertEquals(2, snap.serverObservation!!.userCount)
            assertEquals(3, snap.serverObservation!!.activeFlowCount)
        }

    @Test
    fun defaultAndroidMeshNameTrimsTrailingHyphenAndFallsBackSafely() {
        val boundary = defaultAndroidMeshName("abcdefghijklmnopqrstuvw-xyz")
        assertEquals("abcdefghijklmnopqrstuvw", boundary)
        assertTrue(MeshNodeNameValidator.isValid(boundary))
        assertEquals("pixel-9-pro-xl", defaultAndroidMeshName("Pixel 9 Pro XL"))
        assertEquals("android", defaultAndroidMeshName("中文机型名"))
        assertEquals("android", defaultAndroidMeshName(null))
    }

    @Test
    fun meshControlClientParsesStructuredErrorsAndHidesRawRouteStatus() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val structuredClient =
                MeshControlClient(
                    invokeRoute = { _, _, _ ->
                        throw IllegalStateException(
                            """control route POST "/tsubasax/mesh/create" failed with status 400: """ +
                                """{"code":"invalid_node_name","message":"invalid mesh node name",""" +
                                """"suggestion":"sia-phone"}""",
                        )
                    },
                    ioDispatcher = dispatcher,
                )
            val invalidErr = structuredClient.createNetwork(MeshCreateRequest(name = "Sia")).exceptionOrNull()
            assertTrue(invalidErr is MeshApiException)
            val apiErr = invalidErr as MeshApiException
            assertEquals(MeshApiErrorCode.INVALID_NODE_NAME, apiErr.code)
            assertEquals("sia-phone", apiErr.suggestion)
            assertFalse(apiErr.message.orEmpty().contains("control route"))
            assertFalse(apiErr.message.orEmpty().contains("status 400"))

            val legacyClient =
                MeshControlClient(
                    invokeRoute = { _, _, _ ->
                        throw IllegalStateException(
                            """control route POST "/tsubasax/mesh/create" failed with status 400: """ +
                                """invalid mesh node name "Sia 's Phone"""",
                        )
                    },
                    ioDispatcher = dispatcher,
                )
            val legacyErr =
                legacyClient
                    .createNetwork(
                        MeshCreateRequest(name = "Sia"),
                    ).exceptionOrNull() as MeshApiException
            assertEquals(MeshApiErrorCode.INVALID_NODE_NAME, legacyErr.code)
            assertEquals("sia-s-phone", legacyErr.suggestion)

            val bindTimeoutClient =
                MeshControlClient(
                    invokeRoute = { _, _, _ -> throw IOException("Timed out binding TsubasaVpnService") },
                    ioDispatcher = dispatcher,
                )
            val timeoutErr = bindTimeoutClient.fetchStatus().exceptionOrNull() as MeshApiException
            assertEquals(MeshApiErrorCode.BIND_TIMEOUT, timeoutErr.code)
        }

    @Test
    fun meshControlClientUnwrapsReflectiveGoCorePrefixesForContract2Errors() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val cases =
                listOf(
                    Triple(
                        """Go core call BoxService.invokeControlRoute failed: control route POST """ +
                            """"/tsubasax/mesh/create" failed with status 400: """ +
                            """{"code":"invalid_node_name","message":"invalid mesh node name",""" +
                            """"suggestion":"sia-pixel"}""",
                        MeshApiErrorCode.INVALID_NODE_NAME,
                        "sia-pixel",
                    ),
                    Triple(
                        """Go core call BoxService.invokeControlRoute failed: control route POST """ +
                            """"/tsubasax/mesh/change" failed with status 409: """ +
                            """{"code":"name_conflict","message":"machine name already in use"}""",
                        MeshApiErrorCode.NAME_CONFLICT,
                        null,
                    ),
                    Triple(
                        """VPN IPC call failed: Go core call BoxService.invokeControlRoute failed: """ +
                            """control route POST "/tsubasax/mesh/revoke" failed with status 400: """ +
                            """{"code":"owner_key_required","message":"owner key is required"}""",
                        MeshApiErrorCode.OWNER_KEY_REQUIRED,
                        null,
                    ),
                    Triple(
                        """Go core call BoxService.invokeControlRoute failed: control route POST """ +
                            """"/tsubasax/mesh/leave" failed with status 500: """ +
                            """{"code":"io_error","message":"remove state failed"}""",
                        MeshApiErrorCode.IO_ERROR,
                        null,
                    ),
                )
            for ((rawError, expectedCode, expectedSuggestion) in cases) {
                val client =
                    MeshControlClient(
                        invokeRoute = { _, _, _ -> throw IllegalStateException(rawError) },
                        ioDispatcher = dispatcher,
                    )
                val err = client.createNetwork(MeshCreateRequest(name = "pixel")).exceptionOrNull() as MeshApiException
                assertEquals(expectedCode, err.code)
                assertEquals(expectedSuggestion, err.suggestion)
                assertFalse(err.message.orEmpty().contains("Go core call"))
                assertFalse(err.message.orEmpty().contains("control route"))
                assertFalse(err.message.orEmpty().contains("{\"code\""))
            }

            val unknownReflectedClient =
                MeshControlClient(
                    invokeRoute = { _, _, _ ->
                        throw IllegalStateException(
                            "Go core call BoxService.invokeControlRoute failed: peer unreachable",
                        )
                    },
                    ioDispatcher = dispatcher,
                )
            val unknownErr = unknownReflectedClient.fetchStatus().exceptionOrNull() as MeshApiException
            assertEquals(MeshApiErrorCode.UNKNOWN, unknownErr.code)
            assertEquals("peer unreachable", unknownErr.message)
        }

    @Test
    fun meshActionsAutoEnablesWaitsForReloadRollsBackOnTimeoutAndStopsMeshOnlyOnDisable() =
        runTest {
            val dispatcher = StandardTestDispatcher(testScheduler)
            val host = FakeMeshActionHost()
            host.state = host.state.copy(config = AppConfig(mesh = MeshConfig(enabled = false)))
            var statusChecks = 0
            var stopCalls = 0
            val tunnel =
                object : FallbackTunnelGateway() {
                    override suspend fun stopVpn(): Result<Unit> {
                        stopCalls++
                        return Result.success(Unit)
                    }
                }
            val meshGateway =
                object : FallbackMeshControlGateway() {
                    override suspend fun fetchStatus(): Result<MeshStatusResponse> {
                        statusChecks++
                        return Result.success(MeshStatusResponse(configured = statusChecks >= 2, running = false))
                    }

                    override suspend fun createNetwork(request: MeshCreateRequest): Result<MeshCreateResponse> =
                        Result.success(
                            MeshCreateResponse(
                                ownerKey = "tsubasa-owner:KEY",
                                network = "net-1",
                                name = request.name ?: "android",
                                self = "self-1",
                            ),
                        )
                }
            val actions =
                MeshActions(
                    scope = this,
                    vpnBridge =
                        VpnRuntimeBridge(
                            tunnel,
                            FallbackObservabilityGateway(),
                            FallbackCoreSsotGateway(),
                            meshGateway,
                        ),
                    host = host,
                    ioDispatcher = dispatcher,
                    reloadReadyTimeoutMs = 500L,
                    reloadPollIntervalMs = 20L,
                )

            var invalidOutcome: Result<Unit>? = null
            actions.createNetwork(deviceName = "Sia的手机") { invalidOutcome = it }
            advanceUntilIdle()
            assertTrue(invalidOutcome?.isFailure == true)
            assertEquals(
                MeshApiErrorCode.INVALID_NODE_NAME,
                (invalidOutcome?.exceptionOrNull() as? MeshApiException)?.code,
            )
            assertFalse(host.state.config.mesh.enabled)

            var createOutcome: Result<Unit>? = null
            actions.createNetwork(deviceName = "pixel-9") { createOutcome = it }
            advanceUntilIdle()
            assertTrue(createOutcome?.isSuccess == true)
            assertTrue(host.state.config.mesh.enabled)
            assertEquals("pixel-9", host.state.pendingOwnerKeyReveal?.name)

            actions.setMeshEnabled(false)
            advanceUntilIdle()
            assertFalse(host.state.config.mesh.enabled)
            assertEquals(1, stopCalls)

            val stuckGateway =
                object : FallbackMeshControlGateway() {
                    override suspend fun fetchStatus(): Result<MeshStatusResponse> =
                        Result.success(MeshStatusResponse(configured = false, running = false))
                }
            val stuckActions =
                MeshActions(
                    scope = this,
                    vpnBridge =
                        VpnRuntimeBridge(
                            tunnel,
                            FallbackObservabilityGateway(),
                            FallbackCoreSsotGateway(),
                            stuckGateway,
                        ),
                    host = host,
                    ioDispatcher = dispatcher,
                    reloadReadyTimeoutMs = 80L,
                    reloadPollIntervalMs = 20L,
                )
            var timeoutOutcome: Result<Unit>? = null
            stuckActions.createNetwork(deviceName = "pixel-9") { timeoutOutcome = it }
            advanceUntilIdle()
            assertTrue(timeoutOutcome?.isFailure == true)
            assertEquals(
                MeshApiErrorCode.MESH_NOT_CONFIGURED,
                (timeoutOutcome?.exceptionOrNull() as? MeshApiException)?.code,
            )
            assertFalse(host.state.config.mesh.enabled)
        }

    @Test
    fun resolveLiveSelectedMachineRefreshesNodeAndLinkFromStatus() {
        val oldNode = MeshPeerNode(id = "n-2", name = "old-name", inside = "10.0.0.2", behind = emptyList())
        val selected =
            SelectedMeshMachine(
                networkId = "primary",
                isShare = false,
                isSelf = false,
                node = oldNode,
                linkFromSelf = null,
            )
        val updatedNode =
            MeshPeerNode(id = "n-2", name = "new-name", inside = "10.0.0.2", behind = listOf("192.168.1.0/24"))
        val selfNode = MeshPeerNode(id = "n-1", name = "pixel", links = listOf(MeshPeerLink(to = "n-2", rttMs = 15.0)))
        val status =
            MeshStatusResponse(
                configured = true,
                running = true,
                primary = MeshNetworkView(id = "primary", self = "n-1", nodes = listOf(selfNode, updatedNode)),
            )
        val resolved = resolveLiveSelectedMachine(selected, status)
        assertEquals("new-name", resolved.node.name)
        assertEquals(listOf("192.168.1.0/24"), resolved.node.behind)
        assertEquals(15.0, resolved.linkFromSelf?.rttMs ?: 0.0, 0.01)
    }

    @Test
    fun joinEmptyNameFallbackAwaitingHandshakeLabelAndServerInviteFlag() =
        runTest {
            assertEquals("pixel-9-pro", resolveJoinDeviceName("", "Pixel 9 Pro"))
            assertEquals("android", resolveJoinDeviceName("   ", "中文机型"))
            assertEquals("custom-phone", resolveJoinDeviceName(" custom-phone ", "Pixel 9 Pro"))

            val unsyncedNode = MeshPeerNode(id = "1412f9539af0b822", name = "", inside = "")
            assertEquals(
                "等待首次握手",
                formatPeerLinkTrailing(isSelf = false, link = null, node = unsyncedNode, inNetwork = true),
            )
            assertEquals(
                "等待首次握手",
                formatPeerLinkTrailing(isSelf = false, link = null, inNetwork = false),
            )

            val guide = buildServerJoinGuideCommand("tsubasa-join:SRV1")
            assertTrue(guide.contains("tsubasax-node mesh join 'tsubasa-join:SRV1'"))
            assertTrue(guide.contains("-at <PUBLIC_IP:PORT>"))

            val dispatcher = StandardTestDispatcher(testScheduler)
            val host = FakeMeshActionHost()
            val fakeMesh =
                object : FallbackMeshControlGateway() {
                    override suspend fun invite(request: MeshInviteRequest): Result<MeshInviteResponse> =
                        Result.success(MeshInviteResponse(line = "tsubasa-join:ROLE_${request.can}"))
                }
            val actions =
                MeshActions(
                    scope = this,
                    vpnBridge =
                        VpnRuntimeBridge(
                            FallbackTunnelGateway(),
                            FallbackObservabilityGateway(),
                            FallbackCoreSsotGateway(),
                            fakeMesh,
                        ),
                    host = host,
                    ioDispatcher = dispatcher,
                )

            actions.inviteDevice(role = "server")
            advanceUntilIdle()
            assertTrue(host.state.pendingShareCode?.isServerInvite == true)

            actions.inviteDevice(role = "own")
            advanceUntilIdle()
            assertFalse(host.state.pendingShareCode?.isServerInvite == true)
        }

    private class FakeRemoteMeshGateway : FallbackMeshControlGateway() {
        var proxiesCalled: Boolean = false
        var failNextSwitch: Boolean = false

        override suspend fun getRemoteStatus(
            nodeName: String,
            networkId: String?,
        ): Result<MeshRemoteStatus> =
            when (nodeName) {
                "locked-pc" -> Result.failure(MeshRemoteManageDisabledException())
                "linux-edge" -> Result.failure(MeshRemoteNotFoundException("status 404"))
                else ->
                    Result.success(
                        MeshRemoteStatus(
                            configured = true,
                            running = true,
                            allowRemoteManage = true,
                            mode = "rule",
                            selectedDefault = "jp-1",
                            activeConnections = 3,
                        ),
                    )
            }

        override suspend fun getRemoteServerObservation(
            nodeName: String,
            networkId: String?,
        ): Result<MeshRemoteServerObservation> =
            Result.success(
                MeshRemoteServerObservation(
                    users =
                        listOf(
                            MeshRemoteServerUser(name = "alice", sessions = 1, flows = 2),
                            MeshRemoteServerUser(name = "bob", sessions = 1, flows = 1),
                        ),
                    flows =
                        listOf(
                            MeshRemoteServerFlow(user = "alice", kind = "tcp", to = "a.test:443"),
                            MeshRemoteServerFlow(user = "alice", kind = "udp", to = "b.test:443"),
                            MeshRemoteServerFlow(user = "bob", kind = "tcp", to = "c.test:443"),
                        ),
                    flowsSupported = true,
                ),
            )

        override suspend fun getRemoteProxies(
            nodeName: String,
            networkId: String?,
        ): Result<GroupsSnapshot> {
            proxiesCalled = true
            val group = GroupInfo(tag = "默认出口", type = "selector", now = "jp-1", all = listOf("jp-1", "sg-1"))
            return Result.success(GroupsSnapshot(groups = listOf(group)))
        }

        override suspend fun getRemoteConnections(
            nodeName: String,
            networkId: String?,
        ): Result<ConnectionsSnapshot> =
            Result.success(ConnectionsSnapshot(totalCount = 3, uploadTotal = 50L, downloadTotal = 150L))

        override suspend fun switchRemoteOutbound(
            nodeName: String,
            group: String,
            target: String,
            networkId: String?,
            prewarm: Boolean,
            force: Boolean,
        ): Result<MeshRemoteSwitchResult> =
            if (failNextSwitch) {
                val msg = "remote node unreachable after switch; automatic rollback will restore previous state"
                Result.failure(IllegalStateException(msg))
            } else {
                Result.success(
                    MeshRemoteSwitchResult(
                        switched = true,
                        confirmed = true,
                        commitId = "cm-ok",
                        group = group,
                        previous = "jp-1",
                        target = target,
                    ),
                )
            }
    }

    private class FakeMeshActionHost : ViewModelActionHost {
        var state: MainUiState =
            MainUiState(
                configLoaded = true,
                config = AppConfig(mesh = MeshConfig(enabled = true)),
                runtimeStatus = VpnRuntimeStatus(state = VpnLifecycleState.CONNECTED),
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
