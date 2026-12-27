package io.github.shiyang1026.tsubasax.logging

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class RollingFileLogStoreTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun redactionScrubsCredentialsAndSensitiveKeys() {
        assertTrue(TsubasaXLogging.isSensitiveKey("password"))
        assertTrue(TsubasaXLogging.isSensitiveKey("via_psk"))
        assertTrue(TsubasaXLogging.isSensitiveKey("apiKey"))
        assertTrue(TsubasaXLogging.isSensitiveKey("access_token"))
        assertFalse(TsubasaXLogging.isSensitiveKey("outbound"))

        val raw = "connect tsubasa://my-pass@198.51.100.1:443?via=hop-secret&token=abc123&obfs=tls"
        val redacted = TsubasaXLogging.redactUri(raw)
        assertFalse(redacted.contains("my-pass"))
        assertFalse(redacted.contains("hop-secret"))
        assertFalse(redacted.contains("abc123"))
        assertTrue(redacted.contains(TsubasaXLogging.REDACTED_PLACEHOLDER))
        assertTrue(redacted.contains("obfs=tls"))

        val subRaw =
            "fetch https://sub.example.com/subscribe/PATH_TOKEN_1" +
                "?key=K1&auth=A1&pass=P1&sig=S1&signature=SIG1&keep=yes"
        val subRedacted = TsubasaXLogging.redactUri(subRaw)
        for (secret in listOf("PATH_TOKEN_1", "K1", "A1", "P1", "S1", "SIG1")) {
            assertFalse("URI secret leaked: $secret", subRedacted.contains(secret))
        }
        assertTrue(subRedacted.contains("keep=yes"))
        assertFalse(TsubasaXLogging.isSensitiveKey("key"))
        assertFalse(TsubasaXLogging.isSensitiveKey("auth"))
        assertTrue(TsubasaXLogging.isSensitiveKey("owner_key"))
        assertTrue(TsubasaXLogging.isSensitiveKey("ownerKey"))
    }

    @Test
    fun redactionScrubsMeshCredentialsCaseInsensitivelyAndIdempotently() {
        val raw =
            "owner=TSUBASA-OWNER:SECRET_ROOT_KEY join=Tsubasa-Join:JOIN_TOKEN_99 " +
                "share=tsubasa-share:SHARE_TOKEN_42 net=tsubasa-net:PUBLIC_NET_ID"
        val redacted = TsubasaXLogging.redactSensitiveText(raw)
        assertFalse(redacted.contains("SECRET_ROOT_KEY"))
        assertFalse(redacted.contains("JOIN_TOKEN_99"))
        assertFalse(redacted.contains("SHARE_TOKEN_42"))
        assertTrue(redacted.contains("TSUBASA-OWNER:${TsubasaXLogging.REDACTED_PLACEHOLDER}"))
        assertTrue(redacted.contains("Tsubasa-Join:${TsubasaXLogging.REDACTED_PLACEHOLDER}"))
        assertTrue(redacted.contains("tsubasa-share:${TsubasaXLogging.REDACTED_PLACEHOLDER}"))
        assertTrue(redacted.contains("tsubasa-net:PUBLIC_NET_ID"))

        val secondPass = TsubasaXLogging.redactUri(redacted)
        assertEquals(redacted, secondPass)
    }

    @Test
    fun redactionPreservesUtf16OffsetsWithNonAsciiAndSkipsLargeNoMatchText() {
        val withTurkishI =
            "İstanbul İİİ owner=TSUBASA-OWNER:SECRET_AFTER_I join=tsubasa-join:JOIN_AFTER_I txlan_KEY_AFTER_I"
        val redacted = TsubasaXLogging.redactSensitiveText(withTurkishI)
        assertTrue(redacted.startsWith("İstanbul İİİ "))
        assertFalse(redacted.contains("SECRET_AFTER_I"))
        assertFalse(redacted.contains("JOIN_AFTER_I"))
        assertFalse(redacted.contains("KEY_AFTER_I"))
        assertTrue(redacted.contains("TSUBASA-OWNER:${TsubasaXLogging.REDACTED_PLACEHOLDER}"))
        assertTrue(redacted.contains("tsubasa-join:${TsubasaXLogging.REDACTED_PLACEHOLDER}"))
        assertTrue(redacted.contains("txlan_${TsubasaXLogging.REDACTED_PLACEHOLDER}"))
        assertEquals(redacted, TsubasaXLogging.redactSensitiveText(redacted))

        val largeClean = "plain log entry without secrets 1234567890 ".repeat(2000)
        assertSame(largeClean, MeshCredentialRedactor.redact(largeClean))

        val nonSecretPrefix = "mesh info tsubasa-net:public-network-id ok"
        assertSame(nonSecretPrefix, MeshCredentialRedactor.redact(nonSecretPrefix))
    }

    @Test
    fun redactionScrubsTxlanLanKeysCaseInsensitivelyAndIdempotently() {
        assertTrue(TsubasaXLogging.isSensitiveKey("lan_key"))
        assertTrue(TsubasaXLogging.isSensitiveKey("socksKey"))

        val raw =
            "lan key txlan_0123456789abcdef0123456789abcdef and \"TXLAN_DeadBeef99887766554433221100\" " +
                "plus http://tv:txlan_uri_secret@192.168.1.5:7890 empty=txlan_ end"
        val redacted = TsubasaXLogging.redactUri(raw)
        assertFalse(redacted.contains("0123456789abcdef"))
        assertFalse(redacted.contains("DeadBeef99887766"))
        assertFalse(redacted.contains("txlan_uri_secret"))
        assertTrue(redacted.contains("txlan_${TsubasaXLogging.REDACTED_PLACEHOLDER}"))
        assertTrue(redacted.contains("\"TXLAN_${TsubasaXLogging.REDACTED_PLACEHOLDER}\""))
        assertTrue(redacted.contains("http://${TsubasaXLogging.REDACTED_PLACEHOLDER}@192.168.1.5:7890"))
        assertTrue(redacted.contains("empty=txlan_ end"))

        val secondPass = TsubasaXLogging.redactUri(redacted)
        assertEquals(redacted, secondPass)
    }

    @Test
    fun rotatesFilesRespectingCountAndRedactsOnWrite() {
        var now = 1_700_000_000_000L
        val dir = tempFolder.newFolder("logs")
        val store =
            RollingFileLogStore(
                logDir = dir,
                maxFileBytes = 1024L,
                maxFileCount = 3,
                retentionDays = 7,
                clockMillis = { now },
            )

        val payload = "A".repeat(200)
        repeat(25) { idx ->
            now += 1000L
            store.appendRaw(
                level = "INFO",
                tag = "TestTag",
                message = "msg-$idx tsubasa://secret$idx@example.com:443?token=tok$idx $payload",
            )
        }

        val files = store.listLogFilesNewestFirst()
        assertTrue(files.size in 1..3)
        assertTrue(store.totalSizeBytes() <= 3 * 1024L)

        val allContent = files.joinToString("\n") { it.readText() }
        assertFalse(allContent.contains("secret0"))
        assertFalse(allContent.contains("tok24"))
        assertTrue(allContent.contains(TsubasaXLogging.REDACTED_PLACEHOLDER))

        val recent = store.readRecentLines(5)
        assertEquals(5, recent.size)
        assertTrue(recent.last().contains("msg-24"))
    }

    @Test
    fun prunesFilesOlderThanRetentionWindow() {
        var now = 1_700_000_000_000L
        val dir = tempFolder.newFolder("logs-retention")
        val store =
            RollingFileLogStore(
                logDir = dir,
                maxFileBytes = 1024L,
                maxFileCount = 5,
                retentionDays = 7,
                clockMillis = { now },
            )

        store.appendRaw("INFO", "Retention", "old log line")
        assertEquals(1, store.listLogFilesNewestFirst().size)

        now += 8L * 86_400_000L
        val deleted = store.pruneExpired()
        assertEquals(1, deleted)
        assertTrue(store.listLogFilesNewestFirst().isEmpty())
    }
}
