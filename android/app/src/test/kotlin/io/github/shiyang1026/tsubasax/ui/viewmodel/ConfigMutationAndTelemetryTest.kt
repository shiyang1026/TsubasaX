package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.AppProtocolOptions
import io.github.shiyang1026.tsubasax.model.BackupCoreSettings
import io.github.shiyang1026.tsubasax.model.ConfigBackup
import io.github.shiyang1026.tsubasax.model.ConnectionSnapshotItem
import io.github.shiyang1026.tsubasax.model.GroupInfo
import io.github.shiyang1026.tsubasax.model.OutboundTelemetry
import io.github.shiyang1026.tsubasax.model.PathTelemetry
import io.github.shiyang1026.tsubasax.model.PerAppProxyMode
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaParsedNode
import io.github.shiyang1026.tsubasax.ui.home.LinkScoreTier
import io.github.shiyang1026.tsubasax.ui.home.classifyLinkScore
import io.github.shiyang1026.tsubasax.ui.home.computeWeightedActiveLoss
import io.github.shiyang1026.tsubasax.ui.home.formatPathLossSummary
import io.github.shiyang1026.tsubasax.ui.home.normalizeLookCutSites
import io.github.shiyang1026.tsubasax.ui.nodes.NodeFormDraft
import io.github.shiyang1026.tsubasax.ui.nodes.NodeLookDisplay
import io.github.shiyang1026.tsubasax.ui.nodes.formatManualNodeSubtitle
import io.github.shiyang1026.tsubasax.ui.nodes.isLookAutoSiteEnabled
import io.github.shiyang1026.tsubasax.ui.nodes.isSelectablePolicyGroup
import io.github.shiyang1026.tsubasax.ui.nodes.resolveNodeLookDisplay
import io.github.shiyang1026.tsubasax.ui.nodes.sortDisplayGroups
import io.github.shiyang1026.tsubasax.ui.observability.filterConnections
import io.github.shiyang1026.tsubasax.ui.observability.filterLogEntries
import io.github.shiyang1026.tsubasax.ui.observability.formatDisplayChains
import io.github.shiyang1026.tsubasax.ui.observability.formatLogTimestamp
import io.github.shiyang1026.tsubasax.ui.observability.stripAnsiEscapeCodes
import io.github.shiyang1026.tsubasax.ui.settings.formatRulesetUpdatedAt
import io.github.shiyang1026.tsubasax.vpn.hasAllBaselineRulesets
import io.github.shiyang1026.tsubasax.vpn.mergeValidatedNode
import io.github.shiyang1026.tsubasax.vpn.parseRollingLogLine
import io.github.shiyang1026.tsubasax.vpn.toTsubasaParsedNode
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File
import java.nio.file.Files
import java.time.ZoneOffset

class ConfigMutationAndTelemetryTest {
    @Test
    fun addManualNodesDeduplicatesCollidingNames() {
        val initial =
            AppConfig(
                manualNodes = listOf(AppNodeInput(name = "HK-1", server = "a.example:443")),
            )
        val (updated, added) =
            ConfigMutationHelper.addManualNodesDeduplicated(
                config = initial,
                newNodes =
                    listOf(
                        AppNodeInput(name = "HK-1", server = "b.example:443"),
                        AppNodeInput(name = "HK-1", server = "c.example:443"),
                    ),
            )

        assertEquals(2, added)
        assertEquals(listOf("HK-1", "HK-1-2", "HK-1-3"), updated.manualNodes.map { it.name })
    }

    @Test
    fun togglePerAppPackageIgnoresSelfPackageToPreserveLoopGuard() {
        val selfPkg = "io.github.shiyang1026.tsubasax"
        val start = AppConfig()
        val afterSelf = ConfigMutationHelper.togglePerAppPackage(start, selfPkg, selfPkg)
        assertTrue(afterSelf.perAppProxy.packages.isEmpty())

        val afterOther =
            ConfigMutationHelper.togglePerAppPackage(
                ConfigMutationHelper.setPerAppMode(start, PerAppProxyMode.BYPASS),
                "com.example.chat",
                selfPkg,
            )
        assertEquals(PerAppProxyMode.BYPASS, afterOther.perAppProxy.mode)
        assertEquals(setOf("com.example.chat"), afterOther.perAppProxy.packages)
    }

    @Test
    fun moveUserRuleReordersPrioritiesSafely() {
        val r1 = ConfigMutationHelper.createDomainRule("a.example", TsubasaConstants.GROUP_DEFAULT, false)
        val r2 = ConfigMutationHelper.createDomainRule("b.example", TsubasaConstants.OUTBOUND_DIRECT, false)
        assertEquals("DOMAIN-SUFFIX", r1.rule.kind)
        assertEquals("a.example", r1.rule.pattern)
        assertTrue(r1.rule.domainSuffix.isEmpty())
        var cfg = AppConfig(userRules = listOf(r1, r2))

        cfg = ConfigMutationHelper.moveUserRule(cfg, r2.id, -1)
        assertEquals(listOf(r2.id, r1.id), cfg.userRules.map { it.id })

        val unchanged = ConfigMutationHelper.moveUserRule(cfg, r2.id, -1)
        assertEquals(listOf(r2.id, r1.id), unchanged.userRules.map { it.id })
    }

    @Test
    fun nodeSsotMappingPreservesPskProtocolAndAlsoViaFields() {
        val original =
            AppNodeInput(
                name = "JP-1",
                server = "jp.example:443",
                tcpServer = "jp-tcp.example:443",
                password = "secret",
                psk = "pre-derived-psk",
                viaPassword = "relay-pass",
                viaPsk = "relay-psk",
                transport = "auto",
                obfs = true,
                obfsPrefix = null,
                look = "quic",
                hello = "browser",
                ip = "10.9.0.5/24",
                also = listOf("alt1.example:443", "alt2.example:443"),
                protocol = AppProtocolOptions(paths = 2, fec = true),
                enabled = true,
            )

        val parsed = original.toTsubasaParsedNode()
        assertEquals("alt1.example:443,alt2.example:443", parsed.also)
        assertEquals("relay-pass", parsed.via)
        assertEquals("auto", parsed.transport)
        assertEquals("", parsed.obfsPrefix)
        assertEquals("browser", parsed.hello)
        assertEquals("10.9.0.5/24", parsed.ip)

        val merged =
            original.mergeValidatedNode(
                TsubasaParsedNode(
                    name = "JP-1",
                    server = "jp.example:443",
                    password = "secret",
                    transport = "auto",
                    obfs = true,
                    obfsPrefix = "",
                    look = "quic",
                    hello = "browser",
                    ip = "10.9.0.5/24",
                    also = "alt1.example:443, alt2.example:443",
                    via = "relay-pass",
                ),
            )
        assertEquals("pre-derived-psk", merged.psk)
        assertEquals("relay-psk", merged.viaPsk)
        assertEquals("jp-tcp.example:443", merged.tcpServer)
        assertEquals(AppProtocolOptions(paths = 2, fec = true), merged.protocol)
        assertEquals(listOf("alt1.example:443", "alt2.example:443"), merged.also)
        assertEquals(null, merged.obfsPrefix)
        assertEquals("browser", merged.hello)
        assertEquals("10.9.0.5/24", merged.ip)
    }

    @Test
    fun applyValidatedBackupPreservesDeviceLocalPerAppAndThemeSettings() {
        val local =
            AppConfig(
                dynamicColor = false,
                onboardingCompleted = true,
                perAppProxy =
                    io.github.shiyang1026.tsubasax.model.PerAppProxyConfig(
                        mode = PerAppProxyMode.BYPASS,
                        packages = setOf("com.bank.app"),
                    ),
            )
        val backup =
            ConfigBackup(
                manualNodes = listOf(AppNodeInput(name = "JP-1", server = "jp.example:443")),
                settings = BackupCoreSettings(outboundMode = TsubasaConstants.OUTBOUND_MODE_GLOBAL),
            )

        val restored = ConfigMutationHelper.applyValidatedBackup(local, backup)
        assertEquals(TsubasaConstants.OUTBOUND_MODE_GLOBAL, restored.outboundMode)
        assertEquals(listOf("JP-1"), restored.manualNodes.map { it.name })
        assertFalse(restored.dynamicColor)
        assertTrue(restored.onboardingCompleted)
        assertEquals(setOf("com.bank.app"), restored.perAppProxy.packages)
    }

    @Test
    fun weightedActiveLossPrefersCoreAggregateAndChecksKnownFlagsOnFallback() {
        val coreAggregated =
            OutboundTelemetry(
                lossRate = 0.129,
                lossInRate = 0.129,
                paths =
                    listOf(
                        PathTelemetry(
                            id = 0,
                            active = true,
                            dead = false,
                            known = true,
                            lossRate = 0.0,
                            inKnown = true,
                            lossInRate = 0.129,
                            sent = 500,
                            received = 800,
                        ),
                    ),
            )
        assertEquals(0.129, computeWeightedActiveLoss(coreAggregated), 1e-6)

        val fallbackWeighted =
            OutboundTelemetry(
                lossRate = 0.0,
                paths =
                    listOf(
                        PathTelemetry(id = 0, active = true, dead = false, known = true, lossRate = 0.01, sent = 900),
                        PathTelemetry(id = 1, active = true, dead = false, known = true, lossRate = 0.11, sent = 100),
                        PathTelemetry(id = 2, active = true, dead = false, known = false, lossRate = 0.85, sent = 999),
                        PathTelemetry(id = 3, active = true, dead = true, known = true, lossRate = 0.99, sent = 1000),
                    ),
            )
        assertEquals(0.02, computeWeightedActiveLoss(fallbackWeighted), 1e-6)

        val fallbackInboundOnly =
            OutboundTelemetry(
                lossRate = 0.0,
                paths =
                    listOf(
                        PathTelemetry(
                            id = 0,
                            active = true,
                            dead = false,
                            known = true,
                            lossRate = 0.0,
                            inKnown = true,
                            lossInRate = 0.125,
                            sent = 200,
                            received = 400,
                        ),
                        PathTelemetry(
                            id = 1,
                            active = true,
                            dead = false,
                            known = false,
                            inKnown = false,
                            lossInRate = 0.9,
                            received = 400,
                        ),
                    ),
            )
        assertEquals(0.125, computeWeightedActiveLoss(fallbackInboundOnly), 1e-6)

        assertEquals(
            "↑1.0% / ↓12.5%",
            formatPathLossSummary(
                PathTelemetry(known = true, lossRate = 0.01, inKnown = true, lossInRate = 0.125),
            ),
        )
        assertEquals(
            "↑-- / ↓0.0%",
            formatPathLossSummary(
                PathTelemetry(known = false, lossRate = 0.5, inKnown = true, lossInRate = 0.0),
            ),
        )
    }

    @Test
    fun linkScoreClassificationMatchesCrossPlatformFourTierThresholds() {
        assertEquals(LinkScoreTier.EXCELLENT, classifyLinkScore(100))
        assertEquals(LinkScoreTier.EXCELLENT, classifyLinkScore(85))
        assertEquals(LinkScoreTier.GOOD, classifyLinkScore(84))
        assertEquals(LinkScoreTier.GOOD, classifyLinkScore(70))
        assertEquals(LinkScoreTier.FLUCTUATING, classifyLinkScore(69))
        assertEquals(LinkScoreTier.FLUCTUATING, classifyLinkScore(50))
        assertEquals(LinkScoreTier.DEGRADED, classifyLinkScore(49))
        assertEquals(LinkScoreTier.DEGRADED, classifyLinkScore(0))
    }

    @Test
    fun filtersConnectionsAndLogsAccurately() {
        val conns =
            listOf(
                ConnectionSnapshotItem(id = "1", host = "api.openai.com", chains = listOf("默认出口", "JP-1")),
                ConnectionSnapshotItem(id = "2", host = "baidu.com", chains = listOf("direct")),
            )
        assertEquals(listOf("1"), filterConnections(conns, "", ConnectionFilter.PROXY).map { it.id })
        assertEquals(listOf("2"), filterConnections(conns, "", ConnectionFilter.DIRECT).map { it.id })
        assertEquals(listOf("1"), filterConnections(conns, "openai", ConnectionFilter.ALL).map { it.id })

        val logs =
            listOf(
                TsubasaXLogEntry("t1", "INFO", "VpnService", "started"),
                TsubasaXLogEntry("t2", "ERROR", "Core", "dial failed"),
            )
        assertEquals(listOf("t2"), filterLogEntries(logs, LogLevelFilter.ERROR, "dial").map { it.timestamp })
    }

    @Test
    fun sortsDisplayGroupsDeterministicallyAndDistinguishesSelectableTypes() {
        val shuffled =
            listOf(
                GroupInfo(tag = TsubasaConstants.GROUP_FALLBACK, type = "fallback"),
                GroupInfo(tag = "自定义B", type = "selector"),
                GroupInfo(tag = TsubasaConstants.GROUP_AUTO, type = "urltest"),
                GroupInfo(tag = "自定义A", type = "loadbalance"),
                GroupInfo(tag = TsubasaConstants.GROUP_DEFAULT, type = "selector"),
                GroupInfo(tag = TsubasaConstants.GROUP_DIRECT_CN, type = "selector"),
                GroupInfo(tag = TsubasaConstants.GROUP_AI, type = "selector"),
            )

        val sorted = sortDisplayGroups(shuffled, customGroupOrder = listOf("自定义A", "自定义B"))
        assertEquals(
            listOf(
                TsubasaConstants.GROUP_DEFAULT,
                TsubasaConstants.GROUP_AI,
                TsubasaConstants.GROUP_DIRECT_CN,
                TsubasaConstants.GROUP_AUTO,
                TsubasaConstants.GROUP_FALLBACK,
                "自定义A",
                "自定义B",
            ),
            sorted.map { it.tag },
        )
        assertTrue(isSelectablePolicyGroup(GroupInfo(tag = TsubasaConstants.GROUP_DEFAULT, type = "selector")))
        assertFalse(isSelectablePolicyGroup(GroupInfo(tag = TsubasaConstants.GROUP_AUTO, type = "urltest")))
        assertFalse(isSelectablePolicyGroup(GroupInfo(tag = TsubasaConstants.GROUP_FALLBACK, type = "fallback")))
        assertFalse(isSelectablePolicyGroup(GroupInfo(tag = "自定义A", type = "loadbalance")))
    }

    @Test
    fun collapsesSyntheticOutboundChainTags() {
        assertEquals(
            "Leaseweb-US (UDP) -> 自动选择 -> 默认出口",
            formatDisplayChains(listOf("Leaseweb-US::tsubasa", "Leaseweb-US", "自动选择", "默认出口")),
        )
        assertEquals(
            "Tokyo-1 (AnyTLS) -> 默认出口",
            formatDisplayChains(listOf("Tokyo-1::anytls", "Tokyo-1", "默认出口")),
        )
    }

    @Test
    fun checksBaselineRulesetPresenceAndMergesCrossProcessLogs() {
        val tempDir = Files.createTempDirectory("tsubasax-ruleset-test").toFile()
        try {
            assertFalse(hasAllBaselineRulesets(tempDir))
            for (tag in TsubasaConstants.BUILTIN_RULESET_TAGS) {
                File(tempDir, "$tag.srs").writeBytes(byteArrayOf(1, 2, 3))
            }
            assertTrue(hasAllBaselineRulesets(tempDir))
        } finally {
            tempDir.deleteRecursively()
        }

        val parsed = parseRollingLogLine("2026-12-26T10:00:01.000Z [INFO] TsubasaVpn: tunnel ready")
        assertNotNull(parsed)
        assertEquals("INFO", parsed?.level)
        assertEquals("TsubasaVpn", parsed?.tag)
        assertEquals("tunnel ready", parsed?.message)

        val dup = TsubasaXLogEntry("2026-12-26T10:00:01.000Z", "INFO", "TsubasaVpn", "tunnel ready")
        val merged =
            mergeAndDeduplicateLogs(
                primary = listOf(dup, TsubasaXLogEntry("2026-12-26T10:00:03.000Z", "WARN", "UI", "retry")),
                secondary = listOf(dup, TsubasaXLogEntry("2026-12-26T10:00:02.000Z", "ERROR", "Core", "timeout")),
                maxCount = 2,
            )
        assertEquals(listOf("Core", "UI"), merged.map { it.tag })
    }

    @Test
    fun formatsLogTimestampStripsAnsiAndFormatsRulesetTimestamp() {
        assertEquals("10:01:23.529", formatLogTimestamp("2026-12-26T10:01:23.529Z"))
        assertEquals("00:05:09.123", formatLogTimestamp("2026-12-26T00:05:09.123456Z"))
        assertEquals(
            "INFO[0002] outbound connected",
            stripAnsiEscapeCodes("\u001B[36mINFO\u001B[0m[0002] outbound connected"),
        )
        assertEquals(
            "2026-12-26 10:00",
            formatRulesetUpdatedAt("2026-12-26T10:00:57.987654321Z", ZoneOffset.UTC),
        )
    }

    @Test
    fun nodeFormDraftAllowsEmptySniForLookQuicAndTlsAndPassesThroughSsotMapping() {
        assertTrue(isLookAutoSiteEnabled("quic"))
        assertTrue(isLookAutoSiteEnabled(" QUIC "))
        assertTrue(isLookAutoSiteEnabled("tls"))
        assertFalse(isLookAutoSiteEnabled(""))
        assertFalse(isLookAutoSiteEnabled("none"))

        val quicDraft =
            NodeFormDraft(
                name = "JP-Auto-QUIC",
                server = "198.51.100.10:443",
                password = "secret",
                transport = "udp",
                sni = "   ",
                look = " QUIC ",
                hello = "browser",
            )
        val quicNode = quicDraft.toNodeInput(initial = null, protocol = null)
        assertEquals("quic", quicNode.look)
        assertNull(quicNode.sni)
        assertEquals("browser", quicNode.hello)

        val quicParsed = quicNode.toTsubasaParsedNode()
        assertEquals("quic", quicParsed.look)
        assertNull(quicParsed.sni)
        val mergedQuic = quicNode.mergeValidatedNode(quicParsed)
        assertEquals("quic", mergedQuic.look)
        assertNull(mergedQuic.sni)

        val tlsDraft =
            NodeFormDraft(
                name = "JP-Auto-TLS",
                server = "198.51.100.11:443",
                password = "secret",
                transport = "faketcp",
                sni = "",
                look = "TLS",
            )
        val tlsNode = tlsDraft.toNodeInput(initial = null, protocol = null)
        assertEquals("tls", tlsNode.look)
        assertNull(tlsNode.sni)
        assertEquals("faketcp", tlsNode.transport)
        assertNull(tlsNode.toTsubasaParsedNode().sni)
    }

    @Test
    fun nodeSummaryResolvesAutoSiteAndExplicitSniForLookModes() {
        assertEquals(NodeLookDisplay.QuicAuto, resolveNodeLookDisplay("quic", null))
        assertEquals(NodeLookDisplay.QuicAuto, resolveNodeLookDisplay(" QUIC ", "  "))
        assertEquals(NodeLookDisplay.QuicWithSni("cdn.example"), resolveNodeLookDisplay("quic", " cdn.example "))
        assertEquals(NodeLookDisplay.TlsAuto, resolveNodeLookDisplay("tls", ""))
        assertEquals(NodeLookDisplay.TlsWithSni("tls.example"), resolveNodeLookDisplay("TLS", "tls.example"))
        assertNull(resolveNodeLookDisplay("", "cdn.example"))
        assertNull(resolveNodeLookDisplay(null, null))

        val node = AppNodeInput(name = "JP-1", server = "198.51.100.10:443", transport = "udp", look = "quic")
        assertEquals(
            "198.51.100.10:443 · UDP · QUIC 伪装（自动选站）",
            formatManualNodeSubtitle(node, "QUIC 伪装（自动选站）"),
        )
        assertEquals("198.51.100.10:443 · UDP", formatManualNodeSubtitle(node, null))
    }

    @Test
    fun normalizeLookCutSitesTrimsFiltersBlanksAndDeduplicates() {
        assertEquals(
            listOf("site-a.example", "site-b.example"),
            normalizeLookCutSites(listOf(" site-a.example ", "", "  ", "site-b.example", "site-a.example")),
        )
        assertTrue(normalizeLookCutSites(emptyList()).isEmpty())
    }
}
