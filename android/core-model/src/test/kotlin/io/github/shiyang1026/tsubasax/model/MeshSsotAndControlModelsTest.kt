package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class MeshSsotAndControlModelsTest {
    @Test
    fun appProfileRequestBuilderEmitsConsumerModeMeshAndAllowsPureMeshStartup() {
        val pureMeshConfig =
            AppConfig(
                manualNodes = emptyList(),
                mesh =
                    MeshConfig(
                        enabled = true,
                        enableDht = true,
                        exits =
                            listOf(
                                AppMeshExitInput(
                                    tag = "mesh-tokyo",
                                    exitNode = "tokyo",
                                    viaNode = "hk",
                                    enabled = true,
                                ),
                            ),
                    ),
            )
        assertTrue(pureMeshConfig.hasActiveNodesOrMesh())
        assertTrue(pureMeshConfig.isMeshOnlyMode())

        val req =
            AppProfileRequestBuilder.buildProfileRequest(
                config = pureMeshConfig,
                context =
                    ProfileBuildContext(
                        selfPackageName = "io.github.shiyang1026.tsubasax",
                        meshStateDir = "/data/user/0/app/no_backup/tsubasax-core/work/mesh",
                    ),
            )
        assertTrue(req.nodes.isEmpty())
        assertNotNull(req.mesh)
        assertTrue(req.mesh!!.enabled)
        assertEquals("udp", req.mesh!!.transport)
        assertEquals(true, req.mesh!!.enableDht)
        assertFalse(req.mesh!!.exposeLocalPorts)
        assertTrue(req.mesh!!.allowMeshOnly)
        assertEquals("/data/user/0/app/no_backup/tsubasax-core/work/mesh", req.mesh!!.stateDir)

        val encoded = TsubasaJson.codec.encodeToString(req)
        val meshObj =
            TsubasaJson.codec
                .parseToJsonElement(encoded)
                .jsonObject["mesh"]!!
                .jsonObject
        assertTrue(meshObj["enabled"]!!.jsonPrimitive.boolean)
        assertTrue(meshObj["enable_dht"]!!.jsonPrimitive.boolean)
        assertFalse(meshObj["expose_local_ports"]!!.jsonPrimitive.boolean)
        assertTrue(meshObj["allow_mesh_only"]!!.jsonPrimitive.boolean)
        assertFalse(meshObj["allow_remote_manage"]!!.jsonPrimitive.boolean)
        val exitObj = meshObj["exits"]!!.jsonArray[0].jsonObject
        assertEquals("mesh-tokyo", exitObj["tag"]?.jsonPrimitive?.content)
        assertEquals("tokyo", exitObj["exit_node"]?.jsonPrimitive?.content)
        assertEquals("hk", exitObj["via_node"]?.jsonPrimitive?.content)
    }

    @Test
    fun appProfileRequestBuilderPropagatesExplicitDisableDhtAndOmitsMeshWhenDisabled() {
        val disabledMesh = AppConfig(mesh = MeshConfig(enabled = false))
        assertFalse(disabledMesh.hasActiveNodesOrMesh())
        assertFalse(disabledMesh.isMeshOnlyMode())
        val reqOff = AppProfileRequestBuilder.buildProfileRequest(disabledMesh, ProfileBuildContext("io.pkg"))
        assertNull(reqOff.mesh)

        val dhtOffConfig = AppConfig(mesh = MeshConfig(enabled = true, enableDht = false))
        val json = AppProfileRequestBuilder.buildProfileRequestJson(dhtOffConfig, ProfileBuildContext("io.pkg"))
        val meshObj =
            TsubasaJson.codec
                .parseToJsonElement(json)
                .jsonObject["mesh"]!!
                .jsonObject
        assertFalse(meshObj["enable_dht"]!!.jsonPrimitive.boolean)
        assertFalse(meshObj["expose_local_ports"]!!.jsonPrimitive.boolean)
    }

    @Test
    fun oldAppConfigWithoutMeshDecodesWithSafeDefaults() {
        val legacy = TsubasaJson.codec.decodeFromString<AppConfig>("""{"outbound_mode":"rule"}""")
        assertFalse(legacy.mesh.enabled)
        assertTrue(legacy.mesh.enableDht)
        assertFalse(legacy.mesh.allowRemoteManage)
        assertTrue(legacy.mesh.exits.isEmpty())
        assertEquals(TsubasaConstants.LANGUAGE_SYSTEM, legacy.appLanguage)
    }

    @Test
    fun allowRemoteManageDefaultsFalseAndPropagatesWhenEnabled() {
        val defaultCfg = AppConfig(mesh = MeshConfig(enabled = true))
        val defaultJson = AppProfileRequestBuilder.buildProfileRequestJson(defaultCfg, ProfileBuildContext("io.pkg"))
        val defaultMesh =
            TsubasaJson.codec
                .parseToJsonElement(defaultJson)
                .jsonObject["mesh"]!!
                .jsonObject
        assertFalse(defaultMesh["allow_remote_manage"]!!.jsonPrimitive.boolean)
        assertFalse(defaultMesh["expose_local_ports"]!!.jsonPrimitive.boolean)

        val enabledCfg = AppConfig(mesh = MeshConfig(enabled = true, allowRemoteManage = true))
        val enabledJson = AppProfileRequestBuilder.buildProfileRequestJson(enabledCfg, ProfileBuildContext("io.pkg"))
        val enabledMesh =
            TsubasaJson.codec
                .parseToJsonElement(enabledJson)
                .jsonObject["mesh"]!!
                .jsonObject
        assertTrue(enabledMesh["allow_remote_manage"]!!.jsonPrimitive.boolean)
        assertFalse(enabledMesh["expose_local_ports"]!!.jsonPrimitive.boolean)

        val backup = enabledCfg.toConfigBackup(exportedAt = "2026-12-28T00:00:00Z")
        assertTrue(backup.settings.mesh?.allowRemoteManage == true)
    }

    @Test
    fun decodesMeshRemoteStatusAndSwitchContractPayloads() {
        val statusRaw =
            """
            {
              "configured": true,
              "running": true,
              "allow_remote_manage": true,
              "provider_mode": true,
              "low_memory": false,
              "version": "0.1.0",
              "self_name": "home-pc",
              "mode": "rule",
              "selected_default": "jp-1",
              "active_connections": 9,
              "upload_total": 4096,
              "download_total": 8192,
              "groups": [{"tag": "默认出口", "now": "jp-1"}],
              "pending_commit_id": "abc123"
            }
            """.trimIndent()
        val remoteStatus = TsubasaJson.codec.decodeFromString<MeshRemoteStatus>(statusRaw)
        assertTrue(remoteStatus.configured)
        assertTrue(remoteStatus.running)
        assertTrue(remoteStatus.allowRemoteManage)
        assertEquals("0.1.0", remoteStatus.version)
        assertEquals("home-pc", remoteStatus.selfName)
        assertEquals("rule", remoteStatus.mode)
        assertEquals("jp-1", remoteStatus.selectedDefault)
        assertEquals(9, remoteStatus.activeConnections)
        assertEquals(4096L, remoteStatus.uploadTotal)
        assertEquals(8192L, remoteStatus.downloadTotal)
        assertEquals(1, remoteStatus.groups.size)
        assertEquals("默认出口", remoteStatus.groups[0].tag)
        assertEquals("jp-1", remoteStatus.groups[0].now)
        assertEquals("abc123", remoteStatus.pendingCommitId)

        val switchReq =
            MeshRemoteSwitchRequest(
                group = "默认出口",
                target = "sg-1",
                prewarm = false,
                force = true,
                timeoutMs = 3000,
            )
        val reqObj = TsubasaJson.codec.parseToJsonElement(TsubasaJson.codec.encodeToString(switchReq)).jsonObject
        assertEquals("默认出口", reqObj["group"]?.jsonPrimitive?.content)
        assertEquals("sg-1", reqObj["target"]?.jsonPrimitive?.content)
        assertFalse(reqObj["prewarm"]!!.jsonPrimitive.boolean)
        assertTrue(reqObj["force"]!!.jsonPrimitive.boolean)

        val switchRes =
            TsubasaJson.codec.decodeFromString<MeshRemoteSwitchResult>(
                """{"switched":true,"confirmed":true,"rolled_back":false,"commit_id":"c-1","group":"默认出口",""" +
                    """"previous":"jp-1","target":"sg-1","prewarmed":true,"forced":false}""",
            )
        assertTrue(switchRes.switched)
        assertTrue(switchRes.confirmed)
        assertFalse(switchRes.rolledBack)
        assertEquals("c-1", switchRes.commitId)
        assertEquals("jp-1", switchRes.previous)
        assertEquals("sg-1", switchRes.target)
    }

    @Test
    fun decodesMeshRemoteServerObservationAndRollbackErrorPayloads() {
        val errWithRollback =
            TsubasaJson.codec.decodeFromString<MeshControlErrorResponse>(
                """{"error":"probe failed","rolled_back":true}""",
            )
        assertEquals("probe failed", errWithRollback.error)
        assertEquals(true, errWithRollback.rolledBack)

        val users =
            TsubasaJson.codec.decodeFromString<List<MeshRemoteServerUser>>(
                """[{"name":"alice","sessions":2,"flows":4,"bytes_from_client":100,"bytes_to_client":300}]""",
            )
        val flows =
            TsubasaJson.codec.decodeFromString<List<MeshRemoteServerFlow>>(
                """[{"user":"alice","kind":"tcp","to":"example.com:443","bytes_from_client":50}]""",
            )
        val obs = MeshRemoteServerObservation(users = users, flows = flows, flowsSupported = true)
        assertEquals(1, obs.userCount)
        assertEquals(1, obs.activeFlowCount)
        assertEquals(100L, obs.totalBytesFromClient)
        assertEquals(300L, obs.totalBytesToClient)
        val fallbackObs = MeshRemoteServerObservation(users = users, flows = emptyList(), flowsSupported = false)
        assertEquals(4, fallbackObs.activeFlowCount)
    }

    @Test
    fun decodesMeshStatusViewAndNodeThingsPayloads() {
        val status = TsubasaJson.codec.decodeFromString<MeshStatusResponse>(sampleMeshStatusJson())
        assertTrue(status.configured)
        assertEquals("mesh", status.endpoint)
        assertTrue(status.running)
        assertFalse(status.providerMode)
        assertTrue(status.lowMemory)
        assertTrue(status.enableDht)

        val primary = status.primary
        assertNotNull(primary)
        assertEquals("primary", primary!!.id)
        assertEquals("pixel", primary.selfName)
        assertTrue(primary.joined)
        assertFalse(primary.late)
        assertEquals(2, primary.nodes.size)
        val tokyo = primary.nodes.first { it.name == "tokyo" }
        assertTrue(tokyo.isExitEligible())
        assertEquals("tokyo.internal", tokyo.internalFqdn())
        assertEquals(listOf("192.168.10.0/24"), tokyo.behind)

        val link = primary.linkFromSelfTo(tokyo.id)
        assertNotNull(link)
        assertEquals(24.5, link!!.rttMs, 0.01)
        assertTrue(link.via)
        assertEquals("hk", link.by)

        assertEquals(1, primary.invitations.size)
        assertEquals("inv-1", primary.invitations[0].id)
        assertTrue(primary.invitations[0].guest)
        assertEquals("tokyo", primary.invitations[0].only[0].of)
        assertEquals(":8096", primary.invitations[0].only[0].what)

        assertEquals(1, status.exits.size)
        assertTrue(status.exits[0].relayEligible)

        val thingsResp =
            TsubasaJson.codec.decodeFromString<MeshNodeThingsResponse>(
                """{"node":"nas","things":[{"port":8096,"program":"jellyfin","speaks":"http","title":"Media"}]}""",
            )
        assertEquals("nas", thingsResp.node)
        assertEquals(1, thingsResp.things.size)
        assertEquals(8096, thingsResp.things[0].port)
        assertEquals("jellyfin", thingsResp.things[0].program)
        assertEquals("http", thingsResp.things[0].speaks)
        assertEquals("Media", thingsResp.things[0].title)

        val revokeResp =
            TsubasaJson.codec.decodeFromString<MeshRevokeResponse>(
                """{"ok":true,"with":[{"ID":"node-2","Name":"guest-1"}]}""",
            )
        assertTrue(revokeResp.ok)
        assertEquals("node-2", revokeResp.with[0].id)
        assertEquals("guest-1", revokeResp.with[0].name)
    }

    private fun sampleMeshStatusJson(): String =
        """
        {
          "configured": true,
          "endpoint": "mesh",
          "running": true,
          "provider_mode": false,
          "low_memory": true,
          "enable_dht": true,
          "primary": {
            "id": "primary",
            "is_share": false,
            "self": "node-self",
            "self_name": "pixel",
            "digest": "aabbcc",
            "sent": 42,
            "handed_on_bytes": 1024,
            "in": true,
            "late": false,
            "inside": ["10.1.2.3/32"],
            "nodes": ${sampleMeshNodesJson()},
            "invitations": [
              {
                "id": "inv-1",
                "can": "",
                "until": "2026-12-28T12:00:00Z",
                "guest": true,
                "only": [{"of": "tokyo", "what": ":8096"}]
              }
            ],
            "exits": [
              {"id": "node-tokyo", "name": "tokyo", "network": "primary", "relay_eligible": true}
            ]
          },
          "shares": [],
          "exits": [
            {"id": "node-tokyo", "name": "tokyo", "network": "primary", "relay_eligible": true}
          ]
        }
        """.trimIndent()

    private fun sampleMeshNodesJson(): String =
        """
        [
          {
            "id": "node-self",
            "name": "pixel",
            "can": "open,admit",
            "rank": 1,
            "by": "",
            "inside": "10.1.2.3",
            "behind": [],
            "signed_at": [],
            "at": [],
            "runs": "tsubasax",
            "said": 5,
            "links": [
              {
                "to": "node-tokyo",
                "name": "tokyo",
                "rtt_ms": 24.5,
                "loss": 0.01,
                "rate_mbps": 85.2,
                "via": true,
                "by": "hk"
              }
            ],
            "guest": false,
            "only": null
          },
          {
            "id": "node-tokyo",
            "name": "tokyo",
            "can": "open,exit,relay",
            "rank": 2,
            "by": "pixel",
            "inside": "10.1.2.4",
            "behind": ["192.168.10.0/24"],
            "signed_at": ["198.51.100.1:443"],
            "at": ["198.51.100.1:443"],
            "runs": "tsubasa-tun",
            "said": 9,
            "links": [],
            "guest": false,
            "only": null
          }
        ]
        """.trimIndent()

    @Test
    fun eligibleRelayPeersExcludesSelfTargetGuestsRevokedAndNonRelay() {
        val target = MeshPeerNode(id = "n-tokyo", name = "tokyo", can = "open,exit,relay")
        val net =
            MeshNetworkView(
                id = "primary",
                self = "n-self",
                nodes =
                    listOf(
                        MeshPeerNode(id = "n-self", name = "pixel", can = "open,relay"),
                        target,
                        MeshPeerNode(id = "n-hk", name = "hk", can = "open,relay"),
                        MeshPeerNode(id = "n-guest", name = "guest", can = "relay", guest = true),
                        MeshPeerNode(id = "n-revoked", name = "old", can = "relay,revoked"),
                        MeshPeerNode(id = "n-leaf", name = "nas", can = "open"),
                    ),
            )
        val relays = net.eligibleRelayPeers(target)
        assertEquals(listOf("hk"), relays.map { it.name })
    }

    @Test
    fun meshNodeNameValidatorEnforcesGoodNameContractAndNormalizesEdgeCases() {
        assertTrue(MeshNodeNameValidator.isValid("a"))
        assertTrue(MeshNodeNameValidator.isValid("pixel-9"))
        assertTrue(MeshNodeNameValidator.isValid("a".repeat(63)))

        assertFalse(MeshNodeNameValidator.isValid(""))
        assertFalse(MeshNodeNameValidator.isValid("-abc"))
        assertFalse(MeshNodeNameValidator.isValid("abc-"))
        assertFalse(MeshNodeNameValidator.isValid("Pixel"))
        assertFalse(MeshNodeNameValidator.isValid("a_b"))
        assertFalse(MeshNodeNameValidator.isValid("a.b"))
        assertFalse(MeshNodeNameValidator.isValid("Sia的手机"))
        assertFalse(MeshNodeNameValidator.isValid("a".repeat(64)))

        assertEquals("sia-macbook-pro", MeshNodeNameValidator.normalize("Sia的 MacBook Pro", fallback = "mac"))
        assertEquals("sia-s-iphone-17", MeshNodeNameValidator.normalize("Sia 's iPhone 17", fallback = "iphone"))
        assertEquals("vps", MeshNodeNameValidator.normalize("vps.example.com", fallback = "machine", stripFqdn = true))
        assertEquals("android", MeshNodeNameValidator.normalize("纯中文!!!", fallback = "android"))

        val truncated24 = MeshNodeNameValidator.normalize("abcdefghijklmnopqrstuvw-xyz", maxLength = 24)
        assertEquals("abcdefghijklmnopqrstuvw", truncated24)
        assertTrue(MeshNodeNameValidator.isValid(truncated24))

        val truncated63 = MeshNodeNameValidator.normalize("${"a".repeat(62)}-bbb", maxLength = 63)
        assertEquals("a".repeat(62), truncated63)
        assertTrue(MeshNodeNameValidator.isValid(truncated63))

        val invalid = MeshNodeNameValidator.validate("Sia 's Pixel")
        assertFalse(invalid.isValid)
        assertEquals(MeshNodeNameError.INVALID_CHAR, invalid.error)
        assertEquals("sia-s-pixel", invalid.suggestion)

        val hyphenErr = MeshNodeNameValidator.validate("-bad-")
        assertEquals(MeshNodeNameError.LEADING_OR_TRAILING_HYPHEN, hyphenErr.error)
        assertEquals("bad", hyphenErr.suggestion)

        val structuredErr =
            TsubasaJson.codec.decodeFromString<MeshControlErrorResponse>(
                """{"code":"invalid_node_name","message":"invalid mesh node name","suggestion":"sia-phone"}""",
            )
        assertEquals("invalid_node_name", structuredErr.code)
        assertEquals("invalid mesh node name", structuredErr.message)
        assertEquals("sia-phone", structuredErr.suggestion)
    }

    @Test
    fun meshNetworkViewDecodesNewDiagnosticFieldsAndFallsBackSafelyForLegacyCore() {
        val modernJson =
            """
            {
              "id": "primary",
              "self": "n-self",
              "in": false,
              "has_public_anchor": true,
              "can_manage": true,
              "pending_peer_count": 2,
              "nodes": []
            }
            """.trimIndent()
        val modern = TsubasaJson.codec.decodeFromString<MeshNetworkView>(modernJson)
        assertFalse(modern.joined)
        assertTrue(modern.effectiveHasPublicAnchor())
        assertTrue(modern.effectiveCanManage())
        assertEquals(2, modern.effectivePendingPeerCount())

        val legacyJson =
            """
            {
              "id": "primary",
              "self": "n-self",
              "nodes": [
                {"id": "n-self", "name": "pixel", "can": "open,own", "inside": "10.0.0.1"},
                {"id": "n-revoked", "name": "old-vps", "can": "exit,revoked", "at": ["1.2.3.4:443"]},
                {"id": "1412f9539af0b822", "name": "", "can": "open", "inside": ""}
              ]
            }
            """.trimIndent()
        val legacy = TsubasaJson.codec.decodeFromString<MeshNetworkView>(legacyJson)
        assertTrue(legacy.joined)
        assertFalse(legacy.effectiveHasPublicAnchor())
        assertTrue(legacy.effectiveCanManage())
        assertEquals(1, legacy.effectivePendingPeerCount())

        val legacyWithAnchor =
            legacy.copy(
                nodes =
                    legacy.nodes +
                        MeshPeerNode(id = "n-vps", name = "vps", can = "exit,relay", at = listOf("198.51.100.1:443")),
            )
        assertTrue(legacyWithAnchor.effectiveHasPublicAnchor())

        val nonAdmin =
            legacy.copy(
                nodes =
                    listOf(
                        MeshPeerNode(id = "n-self", name = "pixel", can = "open", inside = "10.0.0.1"),
                    ),
            )
        assertFalse(nonAdmin.effectiveCanManage())
    }

    @Test
    fun meshNetworkViewEffectiveCanManageFallbackMatchesUpstreamAdmitCapabilities() {
        val admitJson =
            """
            {
              "id": "primary",
              "self": "n-self",
              "in": true,
              "nodes": [
                {"id": "n-self", "name": "pixel", "can": "admit,relay", "inside": "10.0.0.1"}
              ]
            }
            """.trimIndent()
        val admitView = TsubasaJson.codec.decodeFromString<MeshNetworkView>(admitJson)
        assertTrue(admitView.effectiveCanManage())

        val notJoinedView = admitView.copy(joined = false)
        assertFalse(notJoinedView.effectiveCanManage())

        val revokedAdmitView =
            admitView.copy(
                nodes = listOf(MeshPeerNode(id = "n-self", name = "pixel", can = "admit,revoked", inside = "10.0.0.1")),
            )
        assertFalse(revokedAdmitView.effectiveCanManage())

        val invitedAdmitView =
            admitView.copy(
                nodes = listOf(MeshPeerNode(id = "n-self", name = "pixel", can = "admit,invited", inside = "10.0.0.1")),
            )
        assertFalse(invitedAdmitView.effectiveCanManage())
    }

    @Test
    fun meshDiagnosticsResolvesFourPeerStatesAndDisplayTitle() {
        val syncedPeer = MeshPeerNode(id = "abcd1234efgh", name = "nas", inside = "10.0.0.2")
        val unsyncedPeer = MeshPeerNode(id = "1412f9539af0b822", name = "", inside = "")
        val directLink = MeshPeerLink(to = "abcd1234efgh", rttMs = 12.0, via = false)
        val relayLink = MeshPeerLink(to = "abcd1234efgh", rttMs = 45.0, via = true, by = "vps")

        assertEquals(
            MeshPeerStatus.SELF,
            MeshDiagnostics.resolvePeerStatus(syncedPeer, isSelf = true, inNetwork = false, link = null),
        )
        assertEquals(
            MeshPeerStatus.ONLINE_DIRECT,
            MeshDiagnostics.resolvePeerStatus(syncedPeer, isSelf = false, inNetwork = true, link = directLink),
        )
        assertEquals(
            MeshPeerStatus.ONLINE_RELAY,
            MeshDiagnostics.resolvePeerStatus(syncedPeer, isSelf = false, inNetwork = true, link = relayLink),
        )
        assertEquals(
            MeshPeerStatus.AWAITING_HANDSHAKE,
            MeshDiagnostics.resolvePeerStatus(unsyncedPeer, isSelf = false, inNetwork = true, link = null),
        )
        assertEquals(
            MeshPeerStatus.AWAITING_HANDSHAKE,
            MeshDiagnostics.resolvePeerStatus(syncedPeer, isSelf = false, inNetwork = false, link = null),
        )
        assertEquals(
            MeshPeerStatus.OFFLINE,
            MeshDiagnostics.resolvePeerStatus(syncedPeer, isSelf = false, inNetwork = true, link = null),
        )

        assertEquals(
            "nas.internal",
            MeshDiagnostics.resolveNodeDisplayTitle(syncedPeer) { "等待同步设备名 ($it)" },
        )
        assertEquals(
            "等待同步设备名 (1412f953)",
            MeshDiagnostics.resolveNodeDisplayTitle(unsyncedPeer) { "等待同步设备名 ($it)" },
        )
    }

    @Test
    fun meshDiagnosticsResolvesConnectivityDiagnosticStates() {
        val syncedPeer = MeshPeerNode(id = "abcd1234efgh", name = "nas", inside = "10.0.0.2")
        val directLink = MeshPeerLink(to = "abcd1234efgh", rttMs = 12.0, via = false)
        val selfOnly =
            MeshStatusResponse(
                configured = true,
                running = true,
                primary =
                    MeshNetworkView(
                        id = "primary",
                        self = "n-self",
                        joined = true,
                        hasPublicAnchor = false,
                        pendingPeerCount = 0,
                        nodes = listOf(MeshPeerNode(id = "n-self", name = "pixel", inside = "10.0.0.1")),
                    ),
            )
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(selfOnly, enableDht = false),
        )

        val twoNodesNoAnchor =
            selfOnly.copy(
                primary =
                    selfOnly.primary!!.copy(
                        nodes = listOf(MeshPeerNode(id = "n-self", name = "pixel", inside = "10.0.0.1"), syncedPeer),
                    ),
            )
        assertEquals(
            MeshConnectivityDiagnostic.NEEDS_DHT,
            MeshDiagnostics.resolveConnectivityDiagnostic(twoNodesNoAnchor, enableDht = false),
        )
        assertEquals(
            MeshConnectivityDiagnostic.SUGGEST_PUBLIC_ANCHOR,
            MeshDiagnostics.resolveConnectivityDiagnostic(twoNodesNoAnchor, enableDht = true),
        )

        val twoNodesOnline =
            twoNodesNoAnchor.copy(
                primary =
                    twoNodesNoAnchor.primary!!.copy(
                        nodes =
                            listOf(
                                MeshPeerNode(
                                    id = "n-self",
                                    name = "pixel",
                                    inside = "10.0.0.1",
                                    links = listOf(directLink),
                                ),
                                syncedPeer,
                            ),
                    ),
            )
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(twoNodesOnline, enableDht = true),
        )

        val withPublicAnchor =
            twoNodesNoAnchor.copy(
                primary = twoNodesNoAnchor.primary!!.copy(hasPublicAnchor = true),
            )
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(withPublicAnchor, enableDht = false),
        )
    }

    @Test
    fun revokedOutAndExplicitFlagNodesAreFilteredAcrossModelsAndDiagnostics() {
        val raw =
            """
            {
              "configured": true,
              "running": true,
              "primary": {
                "id": "primary",
                "self": "n-self",
                "in": true,
                "nodes": [
                  {
                    "id": "n-self",
                    "name": "pixel",
                    "can": "open,leave,manage,admit",
                    "inside": "10.0.0.1",
                    "links": [{"to": "n-peer", "name": "mac", "rtt_ms": 9.0, "via": false}]
                  },
                  {
                    "id": "n-peer",
                    "name": "mac",
                    "can": "open,leave,manage,admit",
                    "inside": "10.0.0.2"
                  },
                  {
                    "id": "n-revoked-out",
                    "name": "localhost",
                    "can": "out",
                    "at": ["198.51.100.2:4433"],
                    "inside": ""
                  },
                  {
                    "id": "n-revoked-flag",
                    "name": "stale",
                    "can": "exit,relay",
                    "revoked": true,
                    "inside": ""
                  }
                ]
              }
            }
            """.trimIndent()
        val status = TsubasaJson.codec.decodeFromString<MeshStatusResponse>(raw)
        val primary = status.primary!!
        assertEquals(listOf("n-self", "n-peer"), primary.activeNodes().map { it.id })
        assertTrue(primary.nodes[2].isRevoked())
        assertTrue(primary.nodes[3].isRevoked())
        assertFalse(primary.nodes[3].isExitEligible())
        assertFalse(primary.effectiveHasPublicAnchor())
        assertEquals(0, primary.effectivePendingPeerCount())
        assertEquals(
            MeshPeerStatus.OFFLINE,
            MeshDiagnostics.resolvePeerStatus(primary.nodes[2], isSelf = false, inNetwork = true, link = null),
        )
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(status, enableDht = true),
        )

        val revokedSelfStatus =
            status.copy(
                primary =
                    primary.copy(
                        nodes =
                            listOf(
                                MeshPeerNode(id = "n-self", name = "pixel", can = "out", inside = ""),
                                MeshPeerNode(id = "n-peer", name = "mac", can = "open,admit", inside = "10.0.0.2"),
                            ),
                    ),
            )
        assertFalse(revokedSelfStatus.primary!!.effectiveCanManage())
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(revokedSelfStatus, enableDht = false),
        )
        assertEquals(
            MeshConnectivityDiagnostic.HEALTHY,
            MeshDiagnostics.resolveConnectivityDiagnostic(revokedSelfStatus, enableDht = true),
        )
    }
}
