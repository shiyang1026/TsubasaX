package io.github.shiyang1026.tsubasax.logging

import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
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
