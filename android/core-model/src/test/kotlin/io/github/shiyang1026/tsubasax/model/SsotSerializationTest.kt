package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.boolean
import kotlinx.serialization.json.int
import kotlinx.serialization.json.jsonArray
import kotlinx.serialization.json.jsonObject
import kotlinx.serialization.json.jsonPrimitive
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class SsotSerializationTest {
    @Test
    fun appProfileRequestSerializesExactGoJsonKeys() {
        val request = buildFullProfileRequest()
        val encoded = TsubasaJson.codec.encodeToString(request)
        val root = TsubasaJson.codec.parseToJsonElement(encoded).jsonObject

        assertEquals("android", root["platform"]?.jsonPrimitive?.content)
        assertEquals("tun", root["inbound_mode"]?.jsonPrimitive?.content)
        assertEquals("rule", root["outbound_mode"]?.jsonPrimitive?.content)
        assertEquals("/data/cache.db", root["cache_file_path"]?.jsonPrimitive?.content)
        assertEquals("/data/rulesets", root["ruleset_dir"]?.jsonPrimitive?.content)

        val nodeObj = root["nodes"]!!.jsonArray[0].jsonObject
        assertEquals("198.51.100.10:8443", nodeObj["tcp_server"]?.jsonPrimitive?.content)
        assertEquals("hop-secret", nodeObj["via_password"]?.jsonPrimitive?.content)
        assertEquals("ddeeff", nodeObj["via_psk"]?.jsonPrimitive?.content)
        assertEquals("tls", nodeObj["obfs_prefix"]?.jsonPrimitive?.content)
        assertEquals("browser", nodeObj["hello"]?.jsonPrimitive?.content)
        assertEquals("10.9.0.5/24,fd09::5/64", nodeObj["ip"]?.jsonPrimitive?.content)

        val protoObj = nodeObj["protocol"]!!.jsonObject
        assertEquals(2, protoObj["paths"]?.jsonPrimitive?.int)
        assertEquals(4, protoObj["fec_min_redundancy"]?.jsonPrimitive?.int)
        assertTrue(protoObj["no_tail_repair"]!!.jsonPrimitive.boolean)
        assertEquals("30m", protoObj["autotune"]?.jsonPrimitive?.content)
        assertEquals("100M", protoObj["max_rate"]?.jsonPrimitive?.content)
        assertEquals("4194304", protoObj["conn_window"]?.jsonPrimitive?.content)
        assertTrue(protoObj["http3_downgrade"]!!.jsonPrimitive.boolean)
        assertEquals("10s", protoObj["fallback_timeout"]?.jsonPrimitive?.content)

        val groupObj = root["custom_groups"]!!.jsonArray[0].jsonObject
        assertEquals("5m", groupObj["idle_timeout"]?.jsonPrimitive?.content)
        assertTrue(groupObj["interrupt_exist_connections"]!!.jsonPrimitive.boolean)

        val tunObj = root["tun"]!!.jsonObject
        assertEquals(1400, tunObj["mtu"]?.jsonPrimitive?.int)
        assertEquals(
            "io.github.shiyang1026.tsubasax",
            tunObj["exclude_package"]!!.jsonArray[0].jsonPrimitive.content,
        )
    }

    @Test
    fun backupUserRuleSerializesFlatLikeGoEmbeddedStruct() {
        val rule =
            BackupUserRule(
                kind = "DOMAIN",
                pattern = "api.openai.com",
                outbound = TsubasaConstants.GROUP_AI,
                note = "AI routing",
            )
        val encoded = TsubasaJson.codec.encodeToString(rule)
        val obj = TsubasaJson.codec.parseToJsonElement(encoded).jsonObject

        assertEquals("DOMAIN", obj["kind"]?.jsonPrimitive?.content)
        assertEquals("api.openai.com", obj["pattern"]?.jsonPrimitive?.content)
        assertEquals(TsubasaConstants.GROUP_AI, obj["outbound"]?.jsonPrimitive?.content)
        assertEquals("AI routing", obj["note"]?.jsonPrimitive?.content)
        assertNull(obj["app_user_rule"])
    }

    @Test
    fun statusSnapshotDecodesGoCorePayloadAndNestedTsubasaTelemetry() {
        val snapshot = TsubasaJson.codec.decodeFromString<StatusSnapshot>(sampleStatusSnapshotJson())
        assertEquals("Rule", snapshot.mode)
        assertEquals(7, snapshot.activeConnections)
        assertEquals("jp-1", snapshot.selectedDefault)
        assertEquals(42, snapshot.memory.numGoroutine)
        assertEquals(listOf(300L, 400L), snapshot.trafficHistory?.down)

        val telemetry = snapshot.tsubasaTelemetry()
        assertNotNull(telemetry)
        assertEquals(1, telemetry!!.outbounds.size)
        val ob = telemetry.outbounds[0]
        assertEquals("jp-1", ob.tag)
        assertEquals(120.4, ob.btlBwMbps, 0.001)
        assertTrue(ob.fecEnabled)
        assertTrue(ob.harqEnabled)
        assertEquals(2L, ob.fallbackCount)
        assertEquals(1, ob.paths.size)
        assertEquals(495L, ob.paths[0].received)
        assertEquals(1, ob.hops.size)
        assertEquals(200.0, ob.hops[0].btlBwMbps, 0.001)
    }

    @Test
    fun schemaBackwardCompatibilityDefaultsWhenFieldsMissing() {
        val minimalAppConfig = TsubasaJson.codec.decodeFromString<AppConfig>("""{"unknown_v2": 123}""")
        assertEquals(TsubasaConstants.APP_CONFIG_SCHEMA_VERSION, minimalAppConfig.schemaVersion)
        assertEquals(TsubasaConstants.OUTBOUND_MODE_RULE, minimalAppConfig.outboundMode)
        assertEquals(0, minimalAppConfig.tunMtu)
        assertEquals(PerAppProxyMode.OFF, minimalAppConfig.perAppProxy.mode)
        assertTrue(minimalAppConfig.dynamicColor)
        assertEquals(TsubasaConstants.LANGUAGE_SYSTEM, minimalAppConfig.appLanguage)
        assertFalse(minimalAppConfig.onboardingCompleted)

        val minimalRulesetSync =
            TsubasaJson.codec.decodeFromString<RulesetSyncResponse>("""{"rulesets":[{"tag":"geosite-cn"}]}""")
        assertEquals(1, minimalRulesetSync.rulesets.size)
        assertEquals("geosite-cn", minimalRulesetSync.rulesets[0].tag)
        assertTrue(minimalRulesetSync.errors.isEmpty())

        val minimalRuleTry = TsubasaJson.codec.decodeFromString<RuleTryResult>("""{"domain":"example.com"}""")
        assertEquals("example.com", minimalRuleTry.domain)
        assertEquals(-1, minimalRuleTry.ruleIndex)
        assertFalse(minimalRuleTry.matched)
    }

    @Test
    fun appProfileRequestBuilderAppliesSelfExclusionAndClampsMtu() {
        val config =
            AppConfig(
                manualNodes = listOf(AppNodeInput(name = "n1", server = "198.51.100.1:443")),
                subscriptions =
                    listOf(
                        SubscriptionProfile(
                            id = "sub-1",
                            name = "Sub",
                            url = "https://example.com/sub",
                            enabled = true,
                            nodes =
                                listOf(
                                    AppNodeInput(name = "n1", server = "198.51.100.9:443"),
                                    AppNodeInput(name = "n2", server = "198.51.100.2:443"),
                                ),
                        ),
                        SubscriptionProfile(
                            id = "sub-2",
                            name = "Disabled",
                            url = "https://example.com/sub2",
                            enabled = false,
                            nodes = listOf(AppNodeInput(name = "n3", server = "198.51.100.3:443")),
                        ),
                    ),
                perAppProxy =
                    PerAppProxyConfig(
                        mode = PerAppProxyMode.PROXY,
                        packages = setOf("io.github.shiyang1026.tsubasax", "com.android.chrome"),
                    ),
                tunMtu = 300,
            )

        val req =
            AppProfileRequestBuilder.buildProfileRequest(
                config = config,
                context =
                    ProfileBuildContext(
                        selfPackageName = "io.github.shiyang1026.tsubasax",
                        rulesetDir = "/data/user/0/app/files/rulesets",
                    ),
            )

        assertEquals(listOf("n1", "n2"), req.nodes.map { it.name })
        assertEquals(TsubasaConstants.MIN_TUN_MTU, req.tun.mtu)
        assertEquals(listOf("com.android.chrome"), req.tun.includePackage)
        assertTrue(req.tun.excludePackage.isEmpty())

        val json = AppProfileRequestBuilder.buildProfileRequestJson(config, ProfileBuildContext("io.pkg"))
        val parsed = TsubasaJson.codec.parseToJsonElement(json) as JsonObject
        assertEquals("android", parsed["platform"]?.jsonPrimitive?.content)
    }

    @Test
    fun tsubasaParsedNodeMapsHelloAndAutoObfsPrefix() {
        val raw =
            """
            {
              "name": "JP-Hello",
              "server": "edge.example.com:443",
              "password": "secret",
              "transport": "udp",
              "obfs": false,
              "obfs_prefix": "",
              "sni": "cdn.example.com",
              "look": "quic",
              "hello": "browser",
              "ip": "10.9.0.5/24"
            }
            """.trimIndent()
        val parsed = TsubasaJson.codec.decodeFromString<TsubasaParsedNode>(raw)
        assertEquals("browser", parsed.hello)
        assertEquals("10.9.0.5/24", parsed.ip)
        assertEquals("", parsed.obfsPrefix)

        val input = parsed.toAppNodeInput()
        assertEquals("browser", input.hello)
        assertEquals("10.9.0.5/24", input.ip)
        assertNull(input.obfsPrefix)

        val autoObfsNode =
            AppNodeInput(
                name = "JP-AutoObfs",
                server = "edge2.example.com:443",
                password = "secret",
                obfs = true,
                obfsPrefix = null,
            )
        val encoded = TsubasaJson.codec.encodeToString(autoObfsNode)
        val obj = TsubasaJson.codec.parseToJsonElement(encoded).jsonObject
        assertTrue(obj["obfs"]!!.jsonPrimitive.boolean)
        assertNull(obj["obfs_prefix"])
    }

    @Test
    fun lookQuicAndTlsAllowEmptySniAndOmitSniInSsotJson() {
        val quicRaw =
            """
            {
              "name": "JP-QUIC-Auto",
              "server": "198.51.100.10:443",
              "password": "secret",
              "transport": "udp",
              "look": "quic",
              "hello": "browser"
            }
            """.trimIndent()
        val parsedQuic = TsubasaJson.codec.decodeFromString<TsubasaParsedNode>(quicRaw)
        assertNull(parsedQuic.sni)
        assertEquals("quic", parsedQuic.look)
        val quicInput = parsedQuic.toAppNodeInput()
        assertNull(quicInput.sni)
        assertEquals("quic", quicInput.look)
        assertEquals("browser", quicInput.hello)

        val tlsRaw =
            """
            {
              "name": "JP-TLS-Auto",
              "server": "198.51.100.11:443",
              "password": "secret",
              "transport": "faketcp",
              "sni": "   ",
              "look": " tls "
            }
            """.trimIndent()
        val tlsInput = TsubasaJson.codec.decodeFromString<TsubasaParsedNode>(tlsRaw).toAppNodeInput()
        assertNull(tlsInput.sni)
        assertEquals("tls", tlsInput.look)

        val profileJson =
            AppProfileRequestBuilder.buildProfileRequestJson(
                config = AppConfig(manualNodes = listOf(quicInput, tlsInput)),
                context = ProfileBuildContext("io.pkg"),
            )
        val nodesArray =
            TsubasaJson.codec
                .parseToJsonElement(profileJson)
                .jsonObject["nodes"]!!
                .jsonArray
        assertEquals(2, nodesArray.size)
        val quicObj = nodesArray[0].jsonObject
        assertEquals("quic", quicObj["look"]?.jsonPrimitive?.content)
        assertEquals("browser", quicObj["hello"]?.jsonPrimitive?.content)
        assertNull(quicObj["sni"])

        val tlsObj = nodesArray[1].jsonObject
        assertEquals("tls", tlsObj["look"]?.jsonPrimitive?.content)
        assertNull(tlsObj["sni"])
    }

    @Test
    fun appProfileRequestBuilderPreservesAutoMtuForConservativeMode() {
        val config = AppConfig(conservativeMtu = true)
        val req = AppProfileRequestBuilder.buildProfileRequest(config, ProfileBuildContext("io.pkg"))
        assertEquals(0, req.tun.mtu)
        assertTrue(req.tun.conservativeMtu)

        val json = AppProfileRequestBuilder.buildProfileRequestJson(config, ProfileBuildContext("io.pkg"))
        val tunObj =
            TsubasaJson.codec
                .parseToJsonElement(json)
                .jsonObject["tun"]!!
                .jsonObject
        assertNull(tunObj["mtu"])
        assertTrue(tunObj["conservative_mtu"]!!.jsonPrimitive.boolean)
    }

    @Test
    fun appLanguagePreferenceNormalizesAndSerializesBackwardCompatibly() {
        assertEquals(TsubasaConstants.LANGUAGE_SYSTEM, AppLanguagePreference.normalize(null))
        assertEquals(TsubasaConstants.LANGUAGE_SYSTEM, AppLanguagePreference.normalize(""))
        assertEquals(TsubasaConstants.LANGUAGE_SYSTEM, AppLanguagePreference.normalize("auto"))
        assertEquals(TsubasaConstants.LANGUAGE_ZH_CN, AppLanguagePreference.normalize("zh_CN"))
        assertEquals(TsubasaConstants.LANGUAGE_ZH_CN, AppLanguagePreference.normalize("zh-Hans"))
        assertEquals(TsubasaConstants.LANGUAGE_EN, AppLanguagePreference.normalize("EN-US"))
        assertEquals(TsubasaConstants.LANGUAGE_JA, AppLanguagePreference.normalize("ja_JP"))
        assertEquals(TsubasaConstants.LANGUAGE_SYSTEM, AppLanguagePreference.normalize("fr-FR"))

        assertNull(AppLanguagePreference.toBcp47Tag("system"))
        assertEquals("zh-Hans", AppLanguagePreference.toBcp47Tag("zh-CN"))
        assertEquals("en", AppLanguagePreference.toBcp47Tag("en"))
        assertEquals("ja", AppLanguagePreference.toBcp47Tag("ja"))

        val cfg = AppConfig(appLanguage = TsubasaConstants.LANGUAGE_JA)
        val encoded = TsubasaJson.codec.encodeToString(cfg)
        val obj = TsubasaJson.codec.parseToJsonElement(encoded).jsonObject
        assertEquals("ja", obj["app_language"]?.jsonPrimitive?.content)
        val decoded = TsubasaJson.codec.decodeFromString<AppConfig>(encoded)
        assertEquals(TsubasaConstants.LANGUAGE_JA, decoded.appLanguage)
    }

    private fun buildFullProfileRequest(): AppProfileRequest =
        AppProfileRequest(
            platform = TsubasaConstants.PLATFORM_ANDROID,
            inboundMode = TsubasaConstants.INBOUND_TUN,
            outboundMode = TsubasaConstants.OUTBOUND_MODE_RULE,
            nodes = listOf(buildSampleNode()),
            selectedMembers = mapOf(TsubasaConstants.GROUP_DEFAULT to "jp-1"),
            customGroups =
                listOf(
                    AppCustomGroup(
                        tag = "Media",
                        type = "loadbalance",
                        outbounds = listOf("jp-1"),
                        idleTimeout = "5m",
                        strategy = "round-robin",
                        interruptExistConnections = true,
                    ),
                ),
            customRuleSets =
                listOf(
                    AppCustomRuleSet(
                        tag = "custom-ads",
                        url = "https://example.com/ads.srs",
                        format = "binary",
                        reject = true,
                    ),
                ),
            userRules =
                listOf(
                    AppUserRule(
                        kind = "DOMAIN-SUFFIX",
                        pattern = "example.org",
                        outbound = TsubasaConstants.GROUP_DEFAULT,
                    ),
                ),
            dns =
                AppDnsInput(
                    disableFakeIp = false,
                    fakeIpv4Range = TsubasaConstants.DEFAULT_FAKEIP_V4,
                    remoteProtocol = "doh",
                    remoteServer = "1.1.1.1",
                    enableIpv6 = true,
                ),
            tun =
                AppTunInput(
                    mtu = 1400,
                    stack = "gvisor",
                    excludePackage = listOf("io.github.shiyang1026.tsubasax"),
                ),
            cacheFilePath = "/data/cache.db",
            rulesetDir = "/data/rulesets",
        )

    private fun buildSampleNode(): AppNodeInput =
        AppNodeInput(
            name = "jp-1",
            server = "198.51.100.10:443",
            tcpServer = "198.51.100.10:8443",
            password = "secret",
            psk = "aabbcc",
            viaPassword = "hop-secret",
            viaPsk = "ddeeff",
            transport = "udp",
            obfs = true,
            obfsPrefix = "tls",
            sni = "example.com",
            pin = "sha256:0011",
            look = "quic",
            hello = "browser",
            ip = "10.9.0.5/24,fd09::5/64",
            also = listOf("203.0.113.2:443"),
            protocol =
                AppProtocolOptions(
                    paths = 2,
                    hop = "30s",
                    fec = true,
                    fecMinRedundancy = 4,
                    fecResidualTarget = 0.01,
                    harq = true,
                    noTailRepair = true,
                    autotune = "30m",
                    udpOverStream = false,
                    maxRate = "100M",
                    connWindow = 4194304L,
                    mtu = 1350,
                    http3Downgrade = true,
                    rests = true,
                    fallbackTimeout = "10s",
                ),
            enabled = true,
        )

    private fun sampleStatusSnapshotJson(): String =
        """
        {
          "mode": "Rule",
          "upload_total": 102400,
          "download_total": 524288,
          "active_connections": 7,
          "selected_default": "jp-1",
          "memory": {
            "process_footprint": 48000000, "available_memory": 120000000,
            "heap_alloc": 12000000, "heap_inuse": 16000000,
            "heap_idle": 4000000, "heap_released": 2000000, "num_goroutine": 42
          },
          "traffic_history": {
            "interval_seconds": 1, "end_unix": 1700000100,
            "up": [100, 200], "down": [300, 400]
          },
          "plugins": { "tsubasa": ${sampleTsubasaTelemetryJson()} },
          "future_unknown_field": "ignored"
        }
        """.trimIndent()

    private fun sampleTsubasaTelemetryJson(): String =
        """
        {
          "outbounds": [
            {
              "tag": "jp-1", "channel_mode": "udp", "transport": "auto", "active_transport": "udp",
              "quiesced": false, "active_connections": 3, "open_streams": 5,
              "streams_available": true, "datagrams_available": true,
              "rtt_ms": 42.5, "min_rtt_ms": 38.0, "btlbw_mbps": 120.4, "loss_rate": 0.012,
              "fec_enabled": true, "harq_enabled": true, "fec_delivered": 1000,
              "fec_recovered": 12, "fec_repair_rate": 0.012, "max_wire": 1380,
              "window_lo": 16, "window_hi": 64, "bytes_up": 50000, "bytes_down": 250000,
              "secured": true, "active_server": "198.51.100.10:443", "quiesce_count": 1,
              "fallback_count": 2, "fallback_active": false, "http3_downgrade_count": 0,
              "paths": [
                {
                  "id": 0, "active": true, "dead": false, "rtt_ms": 38.2, "loss_rate": 0.01,
                  "known": true, "loss_in_rate": 0.005, "in_known": true, "pressed": false,
                  "sent": 500, "received": 495
                }
              ],
              "hops": [
                {
                  "hop": 1, "min_rtt_ms": 18.0, "loss_rate": 0.0,
                  "btlbw_mbps": 200.0, "window_lo": 32, "window_hi": 128
                }
              ]
            }
          ]
        }
        """.trimIndent()
}
