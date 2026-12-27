package io.github.shiyang1026.tsubasax.data.diagnostics

import io.github.shiyang1026.tsubasax.logging.RollingFileLogStore
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.SubscriptionProfile
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder
import java.io.File
import java.util.Random
import java.util.zip.ZipFile

class DiagnosticBundleExporterTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun exportsBundleWithoutAnyPlaintextCredentials() {
        val logDir = tempFolder.newFolder("diag-logs")
        val logStore = RollingFileLogStore(logDir = logDir, maxFileBytes = 64 * 1024L, maxFileCount = 3)
        logStore.appendRaw("INFO", "Core", "dial tsubasa://LOG_SECRET_PW@198.51.100.1:443?via=LOG_VIA_SECRET")
        logStore.appendRaw(
            "WARN",
            "Sub",
            "fetch failed https://sub.example.com/subscription/LOG_SUB_PATH?sig=LOG_SIG&auth=LOG_AUTH",
        )

        val exporter = DiagnosticBundleExporter()
        val outputZip = File(tempFolder.root, "bundle.zip")
        val extraEndpoint =
            "endpoint https://admin:EXTRA_PW@api.example.com/sub/EXTRA_SUB_TOKEN" +
                "?api_key=EXTRA_KEY&pass=EXTRA_PASS&signature=EXTRA_SIG"
        val result =
            exporter.exportBundle(
                outputFile = outputZip,
                config = sampleConfigWithSecrets(),
                metadata =
                    DiagnosticMetadata(
                        exportedAt = "2026-12-26T00:00:00Z",
                        appVersion = "0.1.0",
                        androidSdkInt = 36,
                        deviceModel = "Pixel Test",
                        supportedAbis = listOf("arm64-v8a"),
                    ),
                logStore = logStore,
                extraTextFiles = mapOf("snapshot.txt" to extraEndpoint),
            )

        assertTrue(result.outputFile.isFile)
        assertTrue(result.sizeBytes > 0L)
        assertFalse(result.truncatedByQuota)

        val entriesText = readAllZipEntries(outputZip)
        assertTrue(entriesText.containsKey("metadata.json"))
        assertTrue(entriesText.containsKey("config-summary.json"))
        assertTrue(entriesText.keys.any { it.startsWith("logs/") })

        val combined = entriesText.values.joinToString("\n")
        for (secret in forbiddenSecrets()) {
            assertFalse("Secret leaked into diagnostic bundle: $secret", combined.contains(secret))
        }
        assertTrue(combined.contains(TsubasaXLogging.REDACTED_PLACEHOLDER))
    }

    private fun sampleConfigWithSecrets(): AppConfig =
        AppConfig(
            manualNodes =
                listOf(
                    AppNodeInput(
                        name = "node-1",
                        server = "198.51.100.1:443",
                        password = "NODE_PLAIN_PASSWORD",
                        psk = "NODE_DERIVED_PSK_HEX",
                        viaPassword = "NODE_VIA_PASSWORD",
                        viaPsk = "NODE_VIA_PSK_HEX",
                    ),
                ),
            subscriptions =
                listOf(
                    SubscriptionProfile(
                        id = "sub-1",
                        name = "PrivateSub",
                        url =
                            "https://user:BASIC_PASS@sub.example.com/sub/SUB_PATH_SECRET" +
                                "?token=QUERY_TOKEN_SECRET&key=SUB_QUERY_KEY&flag=1",
                        lastError = "HTTP 500 at https://sub.example.com/subscribe/ERR_SUB_TOKEN?auth=ERR_AUTH",
                        nodes =
                            listOf(
                                AppNodeInput(
                                    name = "sub-node",
                                    server = "198.51.100.2:443",
                                    password = "SUB_NODE_PASSWORD",
                                    psk = "SUB_NODE_PSK",
                                ),
                            ),
                    ),
                ),
        )

    private fun forbiddenSecrets(): List<String> =
        listOf(
            "NODE_PLAIN_PASSWORD",
            "NODE_DERIVED_PSK_HEX",
            "NODE_VIA_PASSWORD",
            "NODE_VIA_PSK_HEX",
            "BASIC_PASS",
            "SUB_PATH_SECRET",
            "QUERY_TOKEN_SECRET",
            "SUB_NODE_PASSWORD",
            "SUB_NODE_PSK",
            "LOG_SECRET_PW",
            "LOG_VIA_SECRET",
            "LOG_SUB_PATH",
            "LOG_SIG",
            "LOG_AUTH",
            "EXTRA_PW",
            "EXTRA_KEY",
            "EXTRA_SUB_TOKEN",
            "EXTRA_PASS",
            "EXTRA_SIG",
            "SUB_QUERY_KEY",
            "ERR_SUB_TOKEN",
            "ERR_AUTH",
        )

    @Test
    fun enforcesHardZipSizeQuotaWithTruncation() {
        val logDir = tempFolder.newFolder("diag-quota-logs")
        val logStore = RollingFileLogStore(logDir = logDir, maxFileBytes = 512 * 1024L, maxFileCount = 3)
        val rng = Random(42L)
        val alphabet = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789"
        repeat(600) { idx ->
            val noisy = CharArray(120) { alphabet[rng.nextInt(alphabet.length)] }.concatToString()
            logStore.appendRaw("DEBUG", "Flood", "line-$idx $noisy")
        }

        val maxBudget = 24 * 1024L
        val exporter = DiagnosticBundleExporter(maxBundleBytes = maxBudget)
        val outputZip = File(tempFolder.root, "bounded.zip")
        val result =
            exporter.exportBundle(
                outputFile = outputZip,
                config = AppConfig(),
                metadata =
                    DiagnosticMetadata(
                        exportedAt = "2026-12-26T00:00:00Z",
                        appVersion = "0.1.0",
                        androidSdkInt = 36,
                        deviceModel = "Pixel Test",
                    ),
                logStore = logStore,
            )

        assertTrue("Bundle ${result.sizeBytes} exceeded budget $maxBudget", result.sizeBytes <= maxBudget)
        assertTrue(result.truncatedByQuota)
        val entries = readAllZipEntries(outputZip)
        assertTrue(entries.containsKey("metadata.json"))
        assertTrue(entries.containsKey("config-summary.json"))
    }

    @Test
    fun excludesMeshStateDirectoryAndRedactsMeshSecrets() {
        val logDir = tempFolder.newFolder("diag-mesh-logs")
        val logStore = RollingFileLogStore(logDir = logDir, maxFileBytes = 64 * 1024L, maxFileCount = 2)
        logStore.appendRaw(
            "WARN",
            "Mesh",
            "join failed for tsubasa-join:MESH_LOG_JOIN_SECRET owner=tsubasa-owner:MESH_LOG_OWNER_SECRET " +
                "net=tsubasa-net:SAFE_NET_ID",
        )

        val exporter = DiagnosticBundleExporter()
        val outputZip = File(tempFolder.root, "mesh-bundle.zip")
        exporter.exportBundle(
            outputFile = outputZip,
            config = AppConfig(),
            metadata =
                DiagnosticMetadata(
                    exportedAt = "2026-12-27T00:00:00Z",
                    appVersion = "0.1.0",
                    androidSdkInt = 36,
                    deviceModel = "Pixel Test",
                ),
            logStore = logStore,
            extraTextFiles =
                mapOf(
                    "mesh/primary/private.key" to "RAW_MESH_PRIVATE_KEY",
                    "work/MESH/shares/s1/map" to "RAW_MESH_SHARE_MAP",
                    "notes.txt" to "share tsubasa-share:EXTRA_SHARE_SECRET keep tsubasa-net:SAFE_NET_ID",
                ),
        )

        val entries = readAllZipEntries(outputZip)
        assertFalse(entries.keys.any { it.contains("private.key") || it.contains("map") })
        assertTrue(entries.containsKey("extra/notes.txt"))
        val combined = entries.values.joinToString("\n")
        assertFalse(combined.contains("RAW_MESH_PRIVATE_KEY"))
        assertFalse(combined.contains("RAW_MESH_SHARE_MAP"))
        assertFalse(combined.contains("MESH_LOG_JOIN_SECRET"))
        assertFalse(combined.contains("MESH_LOG_OWNER_SECRET"))
        assertFalse(combined.contains("EXTRA_SHARE_SECRET"))
        assertTrue(combined.contains("tsubasa-net:SAFE_NET_ID"))
    }

    private fun readAllZipEntries(file: File): Map<String, String> {
        val out = LinkedHashMap<String, String>()
        ZipFile(file).use { zip ->
            val entries = zip.entries()
            while (entries.hasMoreElements()) {
                val entry = entries.nextElement()
                out[entry.name] = zip.getInputStream(entry).bufferedReader().readText()
            }
        }
        return out
    }
}
