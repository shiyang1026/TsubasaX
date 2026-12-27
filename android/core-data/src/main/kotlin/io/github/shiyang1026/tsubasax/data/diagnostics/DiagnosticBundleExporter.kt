package io.github.shiyang1026.tsubasax.data.diagnostics

import io.github.shiyang1026.tsubasax.data.storage.AtomicFileWriter
import io.github.shiyang1026.tsubasax.logging.RollingFileLogStore
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.encodeToString
import kotlinx.serialization.json.JsonArray
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.JsonObject
import kotlinx.serialization.json.JsonPrimitive
import java.io.File
import java.io.FileOutputStream
import java.io.FilterOutputStream
import java.io.IOException
import java.io.OutputStream
import java.nio.charset.StandardCharsets
import java.util.Locale
import java.util.zip.Deflater
import java.util.zip.ZipEntry
import java.util.zip.ZipOutputStream

@Serializable
data class DiagnosticMetadata(
    @SerialName("exported_at")
    val exportedAt: String,
    @SerialName("app_version")
    val appVersion: String,
    @SerialName("android_sdk_int")
    val androidSdkInt: Int,
    @SerialName("device_model")
    val deviceModel: String,
    @SerialName("supported_abis")
    val supportedAbis: List<String> = emptyList(),
    @SerialName("pss_bytes")
    val pssBytes: Long? = null,
    @SerialName("log_total_bytes")
    val logTotalBytes: Long = 0L,
    @SerialName("ruleset_total_bytes")
    val rulesetTotalBytes: Long = 0L,
)

data class DiagnosticExportResult(
    val outputFile: File,
    val sizeBytes: Long,
    val includedLogFiles: Int,
    val truncatedByQuota: Boolean,
)

class DiagnosticBundleExporter(
    private val maxBundleBytes: Long = TsubasaConstants.MAX_DIAGNOSTIC_BUNDLE_BYTES,
) {
    fun buildRedactedConfigSummaryJson(config: AppConfig): String {
        val scrubbed =
            config.copy(
                manualNodes =
                    config.manualNodes.map { node ->
                        node.copy(
                            password = null,
                            psk = null,
                            viaPassword = null,
                            viaPsk = null,
                        )
                    },
                subscriptions =
                    config.subscriptions.map { sub ->
                        sub.copy(
                            url = redactEndpointUrl(sub.url),
                            nodes =
                                sub.nodes.map { node ->
                                    node.copy(
                                        password = null,
                                        psk = null,
                                        viaPassword = null,
                                        viaPsk = null,
                                    )
                                },
                        )
                    },
                customRuleSets =
                    config.customRuleSets.map { rs ->
                        rs.copy(url = redactEndpointUrl(rs.url))
                    },
            )
        val rawTree = TsubasaJson.codec.encodeToJsonElement(AppConfig.serializer(), scrubbed)
        val sanitizedTree = sanitizeJsonElement(rawTree)
        return TsubasaJson.prettyCodec.encodeToString(JsonElement.serializer(), sanitizedTree)
    }

    fun exportBundle(
        outputFile: File,
        config: AppConfig,
        metadata: DiagnosticMetadata,
        logStore: RollingFileLogStore? = null,
        extraTextFiles: Map<String, String> = emptyMap(),
    ): DiagnosticExportResult {
        val parent = outputFile.parentFile
        if (parent != null && !parent.exists() && !parent.mkdirs()) {
            throw IOException("Failed to create diagnostic output directory: ${parent.absolutePath}")
        }
        val effectiveBudget = maxBundleBytes.coerceAtLeast(MIN_BUNDLE_BYTES)
        val tempFile = File.createTempFile("${outputFile.name}.", ".tmp", parent)
        var includedLogs = 0
        var truncated = false

        try {
            val counting = CountingOutputStream(FileOutputStream(tempFile))
            ZipOutputStream(counting).use { zos ->
                zos.setLevel(Deflater.BEST_SPEED)

                val metaElement =
                    TsubasaJson.codec.encodeToJsonElement(DiagnosticMetadata.serializer(), metadata)
                val metaJson =
                    TsubasaJson.prettyCodec.encodeToString(
                        JsonElement.serializer(),
                        sanitizeJsonElement(metaElement),
                    )
                writeEntryText(zos, "metadata.json", metaJson)

                val configSummary = buildRedactedConfigSummaryJson(config)
                writeEntryText(zos, "config-summary.json", configSummary)

                truncated =
                    writeExtraEntries(
                        zos = zos,
                        counting = counting,
                        extraTextFiles = extraTextFiles,
                        maxBundleBytes = effectiveBudget,
                    )

                val logFiles =
                    logStore
                        ?.listLogFilesNewestFirst()
                        .orEmpty()
                        .filterNot { isExcludedMeshStatePath(it.absolutePath) }
                val logResult =
                    writeLogEntries(
                        zos = zos,
                        counting = counting,
                        logFiles = logFiles,
                        maxBundleBytes = effectiveBudget,
                        alreadyTruncated = truncated,
                    )
                includedLogs = logResult.first
                truncated = logResult.second
            }

            val finalSize = tempFile.length()
            if (finalSize > effectiveBudget) {
                throw IOException("Diagnostic bundle exceeded budget ($finalSize > $effectiveBudget)")
            }
            AtomicFileWriter.moveAtomically(tempFile, outputFile)
            return DiagnosticExportResult(
                outputFile = outputFile,
                sizeBytes = finalSize,
                includedLogFiles = includedLogs,
                truncatedByQuota = truncated,
            )
        } catch (ex: IOException) {
            tempFile.delete()
            throw ex
        }
    }

    internal fun redactEndpointUrl(rawUrl: String): String = TsubasaXLogging.redactUri(rawUrl.trim())

    internal fun sanitizeJsonElement(element: JsonElement): JsonElement =
        when (element) {
            is JsonObject -> {
                val filtered = LinkedHashMap<String, JsonElement>(element.size)
                for ((key, value) in element) {
                    filtered[key] =
                        if (TsubasaXLogging.isSensitiveKey(key)) {
                            JsonPrimitive(TsubasaXLogging.REDACTED_PLACEHOLDER)
                        } else {
                            sanitizeJsonElement(value)
                        }
                }
                JsonObject(filtered)
            }

            is JsonArray -> JsonArray(element.map { sanitizeJsonElement(it) })
            is JsonPrimitive -> {
                if (element.isString) {
                    JsonPrimitive(TsubasaXLogging.redactUri(element.content))
                } else {
                    element
                }
            }
        }

    private fun sanitizeTextBlock(raw: String): String =
        raw
            .lineSequence()
            .joinToString("\n") { line -> TsubasaXLogging.redactUri(line) }

    private fun writeEntryText(
        zos: ZipOutputStream,
        entryName: String,
        text: String,
    ) {
        zos.putNextEntry(ZipEntry(entryName))
        zos.write(text.toByteArray(StandardCharsets.UTF_8))
        zos.closeEntry()
    }

    private fun writeBudgetedTextEntry(
        zos: ZipOutputStream,
        counting: CountingOutputStream,
        entryName: String,
        text: String,
        maxBundleBytes: Long,
    ): Boolean {
        val bytes = text.toByteArray(StandardCharsets.UTF_8)
        zos.putNextEntry(ZipEntry(entryName))
        var offset = 0
        var entryRawWritten = 0L
        var complete = true
        while (offset < bytes.size) {
            val chunk = minOf(WRITE_CHUNK_BYTES, bytes.size - offset)
            if (exceedsWorstCaseBudget(counting, entryRawWritten + chunk, maxBundleBytes)) {
                zos.write(TRUNCATED_MARKER_BYTES)
                complete = false
                break
            }
            zos.write(bytes, offset, chunk)
            entryRawWritten += chunk.toLong()
            offset += chunk
        }
        zos.closeEntry()
        return complete
    }

    private fun writeExtraEntries(
        zos: ZipOutputStream,
        counting: CountingOutputStream,
        extraTextFiles: Map<String, String>,
        maxBundleBytes: Long,
    ): Boolean {
        var truncated = false
        val entries =
            extraTextFiles.entries
                .filterNot { (name, _) -> isExcludedMeshStatePath(name) }
                .mapNotNull { (name, rawText) ->
                    sanitizeZipEntryName(name).takeIf { it.isNotEmpty() }?.let { it to rawText }
                }
        for ((safeName, rawText) in entries) {
            val hasBudget = remainingBudget(counting, maxBundleBytes) > ZIP_OVERHEAD_RESERVE
            val wroteFull =
                hasBudget &&
                    writeBudgetedTextEntry(
                        zos = zos,
                        counting = counting,
                        entryName = "extra/$safeName",
                        text = sanitizeTextBlock(rawText),
                        maxBundleBytes = maxBundleBytes,
                    )
            if (!wroteFull) {
                truncated = true
                break
            }
        }
        return truncated
    }

    private fun writeLogEntries(
        zos: ZipOutputStream,
        counting: CountingOutputStream,
        logFiles: List<File>,
        maxBundleBytes: Long,
        alreadyTruncated: Boolean,
    ): Pair<Int, Boolean> {
        var includedLogs = 0
        var truncated = alreadyTruncated
        for (logFile in logFiles) {
            val hasBudget = remainingBudget(counting, maxBundleBytes) > ZIP_OVERHEAD_RESERVE
            if (!hasBudget) {
                truncated = true
            } else {
                val wroteFull =
                    writeBudgetedLogFile(
                        zos = zos,
                        counting = counting,
                        entryName = "logs/${logFile.name}",
                        logFile = logFile,
                        maxBundleBytes = maxBundleBytes,
                    )
                includedLogs++
                if (!wroteFull) {
                    truncated = true
                }
            }
            if (truncated) break
        }
        return includedLogs to truncated
    }

    private fun writeBudgetedLogFile(
        zos: ZipOutputStream,
        counting: CountingOutputStream,
        entryName: String,
        logFile: File,
        maxBundleBytes: Long,
    ): Boolean {
        zos.putNextEntry(ZipEntry(entryName))
        var complete = true
        var entryRawWritten = 0L
        logFile.bufferedReader(StandardCharsets.UTF_8).use { reader ->
            var line = reader.readLine()
            while (line != null && complete) {
                val redactedLine = "${TsubasaXLogging.redactUri(line)}\n"
                val lineBytes = redactedLine.toByteArray(StandardCharsets.UTF_8)
                if (exceedsWorstCaseBudget(counting, entryRawWritten + lineBytes.size, maxBundleBytes)) {
                    zos.write(TRUNCATED_MARKER_BYTES)
                    complete = false
                } else {
                    zos.write(lineBytes)
                    entryRawWritten += lineBytes.size.toLong()
                    line = reader.readLine()
                }
            }
        }
        zos.closeEntry()
        return complete
    }

    // Account for zlib Deflater internal buffering so closeEntry() never overshoots maxBundleBytes.
    private fun exceedsWorstCaseBudget(
        counting: CountingOutputStream,
        entryRawBytes: Long,
        maxBundleBytes: Long,
    ): Boolean {
        val bufferedUpperBound = minOf(entryRawBytes, DEFLATER_MAX_BUFFERED_BYTES)
        val worstCaseTotal = counting.bytesWritten + bufferedUpperBound + ZIP_OVERHEAD_RESERVE
        return worstCaseTotal > maxBundleBytes
    }

    private fun remainingBudget(
        counting: CountingOutputStream,
        maxBundleBytes: Long,
    ): Long = maxBundleBytes - counting.bytesWritten

    internal fun isExcludedMeshStatePath(rawPath: String): Boolean =
        rawPath
            .replace('\\', '/')
            .split('/')
            .any { segment -> segment.trim().lowercase(Locale.ROOT) == MESH_STATE_DIR_SEGMENT }

    private fun sanitizeZipEntryName(rawName: String): String {
        val base = rawName.trim().substringAfterLast('/').substringAfterLast('\\')
        if (base.isEmpty() || base == "." || base == "..") return ""
        return base.filter { c ->
            c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c == '.' || c == '-' || c == '_'
        }
    }

    private class CountingOutputStream(
        out: OutputStream,
    ) : FilterOutputStream(out) {
        var bytesWritten: Long = 0L
            private set

        override fun write(b: Int) {
            out.write(b)
            bytesWritten++
        }

        override fun write(
            b: ByteArray,
            off: Int,
            len: Int,
        ) {
            out.write(b, off, len)
            bytesWritten += len.toLong()
        }
    }

    companion object {
        private const val MESH_STATE_DIR_SEGMENT = "mesh"
        private const val MIN_BUNDLE_BYTES = 16 * 1024L
        private const val ZIP_OVERHEAD_RESERVE = 4 * 1024L
        private const val DEFLATER_MAX_BUFFERED_BYTES = 32 * 1024L
        private const val WRITE_CHUNK_BYTES = 4 * 1024
        private val TRUNCATED_MARKER_BYTES =
            "\n[TRUNCATED_BY_QUOTA]\n".toByteArray(StandardCharsets.UTF_8)
    }
}
