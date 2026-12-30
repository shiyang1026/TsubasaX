package io.github.shiyang1026.tsubasax.model

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test

class PerAppAndUtilitiesTest {
    private val selfPkg = "io.github.shiyang1026.tsubasax"

    @Test
    fun perAppOffAlwaysExcludesSelf() {
        val resolved =
            PerAppProxyConfig(mode = PerAppProxyMode.OFF, packages = setOf("com.example.a"))
                .normalizeForVpn(selfPkg)
        assertEquals(PerAppProxyMode.OFF, resolved.effectiveMode)
        assertTrue(resolved.includePackages.isEmpty())
        assertEquals(listOf(selfPkg), resolved.excludePackages)
    }

    @Test
    fun perAppBypassAddsSelfAndDeduplicatesAndSorts() {
        val resolved =
            PerAppProxyConfig(
                mode = PerAppProxyMode.BYPASS,
                packages = setOf(" com.z.app ", "com.a.app", "", "com.a.app"),
            ).normalizeForVpn(selfPkg)

        assertEquals(PerAppProxyMode.BYPASS, resolved.effectiveMode)
        assertTrue(resolved.includePackages.isEmpty())
        assertEquals(listOf("com.a.app", "com.z.app", selfPkg), resolved.excludePackages)
    }

    @Test
    fun perAppProxyStripsSelfAndFallsBackToOffWhenEmpty() {
        val proxyWithPeer =
            PerAppProxyConfig(
                mode = PerAppProxyMode.PROXY,
                packages = setOf(selfPkg, "com.browser.app"),
            ).normalizeForVpn(selfPkg)
        assertEquals(PerAppProxyMode.PROXY, proxyWithPeer.effectiveMode)
        assertEquals(listOf("com.browser.app"), proxyWithPeer.includePackages)
        assertTrue(proxyWithPeer.excludePackages.isEmpty())

        val proxySelfOnly =
            PerAppProxyConfig(
                mode = PerAppProxyMode.PROXY,
                packages = setOf(selfPkg, "   "),
            ).normalizeForVpn(selfPkg)
        assertEquals(PerAppProxyMode.OFF, proxySelfOnly.effectiveMode)
        assertTrue(proxySelfOnly.includePackages.isEmpty())
        assertEquals(listOf(selfPkg), proxySelfOnly.excludePackages)
    }

    @Test
    fun subscriptionUserinfoParsesStandardAndEdgeCases() {
        val parsed =
            SubscriptionUserinfoParser.parse(
                "upload=1073741824; download=2147483648; total=10737418240; expire=1900000000",
            )
        assertNotNull(parsed)
        assertEquals(1073741824L, parsed!!.uploadBytes)
        assertEquals(2147483648L, parsed.downloadBytes)
        assertEquals(3221225472L, parsed.usedBytes)
        assertEquals(7516192768L, parsed.remainingBytes)
        assertEquals(0.3, parsed.usageRatio!!, 0.0001)
        assertFalse(parsed.isExpired(1899999999L))
        assertTrue(parsed.isExpired(1900000000L))

        val mixedCaseAndZeroExpire =
            SubscriptionUserinfoParser.parse("  UPLOAD=1e6; Download=500; total=2000000; expire=0; unknown=99; ")
        assertNotNull(mixedCaseAndZeroExpire)
        assertEquals(1_000_000L, mixedCaseAndZeroExpire!!.uploadBytes)
        assertEquals(500L, mixedCaseAndZeroExpire.downloadBytes)
        assertNull(mixedCaseAndZeroExpire.expireEpochSeconds)
        assertFalse(mixedCaseAndZeroExpire.isExpired(9999999999L))

        assertNull(SubscriptionUserinfoParser.parse(null))
        assertNull(SubscriptionUserinfoParser.parse("   "))
        assertNull(SubscriptionUserinfoParser.parse("upload=-5; total=abc; broken"))
    }

    @Test
    fun latencyClassificationAndTrafficFormattersHandleBoundaries() {
        assertEquals("http://www.gstatic.com/generate_204", TsubasaConstants.DEFAULT_URL_TEST)
        assertEquals(LatencyTier.UNTESTED, LatencyClassifier.classify(null))
        assertEquals(LatencyTier.TIMEOUT, LatencyClassifier.classify(0))
        assertEquals(LatencyTier.TIMEOUT, LatencyClassifier.classify(-10))
        assertEquals(LatencyTier.GOOD, LatencyClassifier.classify(1))
        assertEquals(LatencyTier.GOOD, LatencyClassifier.classify(249))
        assertEquals(LatencyTier.MODERATE, LatencyClassifier.classify(250))
        assertEquals(LatencyTier.MODERATE, LatencyClassifier.classify(499))
        assertEquals(LatencyTier.HIGH, LatencyClassifier.classify(500))

        assertEquals("0 B", TrafficFormatter.formatBytes(-5))
        assertEquals("512 B", TrafficFormatter.formatBytes(512))
        assertEquals("1.50 KB", TrafficFormatter.formatBytes(1536))
        assertEquals("12.5 MB", TrafficFormatter.formatBytes(13_107_200L))
        assertEquals("1.00 GB/s", TrafficFormatter.formatSpeed(1024L * 1024 * 1024))
        assertEquals("00:05:09", TrafficFormatter.formatDuration(309))
        assertEquals("1d 02:03:04", TrafficFormatter.formatDuration(86400 + 7200 + 180 + 4))
        assertEquals("0.0%", TrafficFormatter.formatLossPercent(Double.NaN))
        assertEquals("2.5%", TrafficFormatter.formatLossPercent(0.025))
        assertEquals("120.5 Mbps", TrafficFormatter.formatMbps(120.5))
        assertEquals("1.25 Gbps", TrafficFormatter.formatMbps(1250.0))
    }
}
