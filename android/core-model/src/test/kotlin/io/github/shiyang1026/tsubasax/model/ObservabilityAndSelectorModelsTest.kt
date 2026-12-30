package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test

class ObservabilityAndSelectorModelsTest {
    @Test
    fun groupsConnectionsByProcessHostAndFallbackWithDeterministicDescendingSort() {
        val connections =
            listOf(
                ConnectionSnapshotItem(
                    id = "c-host-1",
                    host = "api.openai.com",
                    upload = 100L,
                    download = 900L,
                    rule = "DOMAIN-SUFFIX => AI 专线",
                    chains = listOf("US-1::tsubasa", "US-1", "AI 专线"),
                ),
                ConnectionSnapshotItem(
                    id = "c-proc-1",
                    process = "/system/bin/Chrome",
                    host = "example.com",
                    upload = 500L,
                    download = 1500L,
                    rule = "final",
                    chains = listOf("JP-1::tsubasa", "默认出口"),
                ),
                ConnectionSnapshotItem(
                    id = "c-proc-2",
                    processName = "chrome",
                    host = "docs.example.com",
                    upload = 200L,
                    download = 300L,
                    rule = "final",
                    chains = listOf("JP-1::anytls", "默认出口"),
                ),
                ConnectionSnapshotItem(
                    id = "c-unknown",
                    upload = -10L,
                    download = 50L,
                    chains = emptyList(),
                ),
            )

        val groups = ConnectionGrouper.groupConnections(connections)
        assertEquals(3, groups.size)

        val first = groups[0]
        assertEquals("Chrome", first.displayName)
        assertEquals(ConnectionGroupKind.PROCESS, first.kind)
        assertEquals(2, first.connectionCount)
        assertEquals(700L, first.totalUpload)
        assertEquals(1800L, first.totalDownload)
        assertEquals(2500L, first.totalBytes)
        assertEquals("final", first.primaryRule)
        assertEquals("JP-1", first.primaryOutbound)
        assertEquals(listOf("c-proc-1", "c-proc-2"), first.connectionIds)

        val second = groups[1]
        assertEquals("api.openai.com", second.displayName)
        assertEquals(ConnectionGroupKind.HOST, second.kind)
        assertEquals(1000L, second.totalBytes)
        assertEquals("US-1", second.primaryOutbound)

        val third = groups[2]
        assertEquals(ConnectionGrouper.UNKNOWN_GROUP_LABEL, third.displayName)
        assertEquals(ConnectionGroupKind.OTHER, third.kind)
        assertEquals(0L, third.totalUpload)
        assertEquals(50L, third.totalDownload)
        assertEquals(ConnectionGrouper.DEFAULT_RULE_LABEL, third.primaryRule)
        assertEquals(ConnectionGrouper.UNKNOWN_OUTBOUND_LABEL, third.primaryOutbound)
        assertTrue(ConnectionGrouper.groupConnections(emptyList()).isEmpty())
    }

    @Test
    fun groupsConnectionsWithCaseInsensitiveTieBreakingWithoutLowercaseDrift() {
        val tiedConnections =
            listOf(
                ConnectionSnapshotItem(
                    id = "c3",
                    processName = "beta-app",
                    host = "z.example.com",
                    upload = 100L,
                    download = 100L,
                    rule = "Rule-B",
                    chains = listOf("SG-1"),
                ),
                ConnectionSnapshotItem(
                    id = "c2",
                    processName = "Alpha-App",
                    host = "B.example.com",
                    upload = 50L,
                    download = 50L,
                    rule = "rule-b",
                    chains = listOf("US-1"),
                ),
                ConnectionSnapshotItem(
                    id = "c1",
                    processName = "Alpha-App",
                    host = "a.example.com",
                    upload = 50L,
                    download = 50L,
                    rule = "Rule-A",
                    chains = listOf("jp-1"),
                ),
            )

        val groups = ConnectionGrouper.groupConnections(tiedConnections)
        assertEquals(2, groups.size)
        assertEquals("Alpha-App", groups[0].displayName)
        assertEquals(listOf("c1", "c2"), groups[0].connectionIds)
        assertEquals("Rule-A", groups[0].primaryRule)
        assertEquals("jp-1", groups[0].primaryOutbound)
        assertEquals("beta-app", groups[1].displayName)
    }

    @Test
    fun deserializesSelectorSwitchContractsAndDefaults() {
        val request = SelectorSwitchRequest(group = "默认出口", target = "JP-1", force = true)
        assertTrue(request.prewarm)
        assertEquals(TsubasaConstants.DEFAULT_SELECTOR_SWITCH_TIMEOUT_MS, request.timeoutMs)
        val encoded = TsubasaJson.codec.encodeToString(request)
        assertTrue(encoded.contains(""""group":"默认出口""""))
        assertTrue(encoded.contains(""""target":"JP-1""""))
        assertTrue(encoded.contains(""""force":true"""))

        val fullJson =
            """
            {
              "group": "默认出口",
              "previous": "HK-1",
              "target": "JP-1",
              "switched": false,
              "prewarmed": false,
              "forced": false,
              "duration_ms": 1420,
              "reason": "dial timeout"
            }
            """.trimIndent()
        val full = TsubasaJson.codec.decodeFromString<SelectorSwitchResult>(fullJson)
        assertEquals("默认出口", full.group)
        assertEquals("HK-1", full.previous)
        assertEquals("JP-1", full.target)
        assertFalse(full.switched)
        assertEquals(1420L, full.durationMs)
        assertEquals("dial timeout", full.reason)

        val minimal = TsubasaJson.codec.decodeFromString<SelectorSwitchResult>("""{"switched":true}""")
        assertTrue(minimal.switched)
        assertEquals("", minimal.previous)
        assertEquals("", minimal.reason)
    }

    @Test
    fun deserializesOutboundTelemetryScorecardWithLegacyBackwardCompatibility() {
        val fullJson =
            """
            {
              "outbounds": [
                {
                  "tag": "Tokyo-1",
                  "active_transport": "udp",
                  "loss_rate": 0.129,
                  "loss_in_rate": 0.129,
                  "score_points": 85,
                  "score_available": true,
                  "scorecard": "RTT 38ms | Loss 0.2% | Score 85/100",
                  "scorecard_updated_at": "2026-12-27T15:00:00Z"
                },
                {
                  "tag": "Legacy-Node",
                  "active_transport": "tcp"
                }
              ]
            }
            """.trimIndent()

        val decoded = TsubasaJson.codec.decodeFromString<TelemetryResponse>(fullJson)
        assertEquals(2, decoded.outbounds.size)

        val withScore = decoded.outbounds[0]
        assertEquals(0.129, withScore.lossRate, 1e-6)
        assertEquals(0.129, withScore.lossInRate!!, 1e-6)
        assertEquals(85, withScore.scorePoints)
        assertTrue(withScore.scoreAvailable)
        assertEquals("RTT 38ms | Loss 0.2% | Score 85/100", withScore.scorecard)
        assertEquals("2026-12-27T15:00:00Z", withScore.scorecardUpdatedAt)

        val legacy = decoded.outbounds[1]
        assertEquals(0.0, legacy.lossRate, 1e-6)
        assertNull(legacy.lossInRate)
        assertEquals(0, legacy.scorePoints)
        assertFalse(legacy.scoreAvailable)
        assertEquals("", legacy.scorecard)
        assertEquals("", legacy.scorecardUpdatedAt)
    }

    @Test
    fun statusSnapshotDecodeTsubasaTelemetryExposesMalformedPayloadFailure() {
        val malformedJson =
            """
            {
              "mode": "rule",
              "plugins": {
                "tsubasa": "not-an-object"
              }
            }
            """.trimIndent()
        val snapshot = TsubasaJson.codec.decodeFromString<StatusSnapshot>(malformedJson)
        val result = snapshot.decodeTsubasaTelemetry()
        assertTrue(result.isFailure)
        assertTrue(result.exceptionOrNull() is SerializationException)
        assertNull(snapshot.tsubasaTelemetry())

        val noPlugin = StatusSnapshot(mode = "rule")
        assertTrue(noPlugin.decodeTsubasaTelemetry().isSuccess)
        assertNull(noPlugin.decodeTsubasaTelemetry().getOrNull())
    }

    @Test
    fun deserializesOutboundTelemetryLookCutSitesAndCachesSnapshotDecode() {
        val rawSnapshot =
            """
            {
              "mode": "rule",
              "plugins": {
                "tsubasa": {
                  "outbounds": [
                    {
                      "tag": "Tokyo-QUIC",
                      "active_transport": "udp",
                      "look_cut_sites": ["alpha.example", "beta.example"]
                    },
                    {
                      "tag": "Null-Cut-Sites",
                      "active_transport": "udp",
                      "look_cut_sites": null
                    },
                    {
                      "tag": "Legacy-No-Cut-Sites",
                      "active_transport": "udp"
                    }
                  ]
                }
              }
            }
            """.trimIndent()
        val snapshot = TsubasaJson.codec.decodeFromString<StatusSnapshot>(rawSnapshot)
        val first = snapshot.tsubasaTelemetry()
        val second = snapshot.tsubasaTelemetry()
        assertSame(first, second)
        assertEquals(3, first!!.outbounds.size)
        assertEquals(listOf("alpha.example", "beta.example"), first.outbounds[0].lookCutSites)
        assertTrue(first.outbounds[1].lookCutSites.isEmpty())
        assertTrue(first.outbounds[2].lookCutSites.isEmpty())
    }
}
