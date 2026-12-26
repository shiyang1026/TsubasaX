package io.github.shiyang1026.tsubasax.logging

import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import java.io.File
import java.io.FileOutputStream
import java.io.IOException
import java.nio.charset.StandardCharsets

class RollingFileLogStore(
    private val logDir: File,
    private val maxFileBytes: Long = TsubasaConstants.LOG_FILE_MAX_BYTES,
    private val maxFileCount: Int = TsubasaConstants.LOG_MAX_FILE_COUNT,
    private val retentionDays: Int = TsubasaConstants.LOG_RETENTION_DAYS,
    private val clockMillis: () -> Long = System::currentTimeMillis,
) {
    private val lock = Any()
    private val effectiveMaxFileBytes = maxFileBytes.coerceAtLeast(MIN_FILE_BYTES)
    private val effectiveMaxFileCount = maxFileCount.coerceAtLeast(1)
    private val retentionMillis = retentionDays.coerceAtLeast(1).toLong() * MILLIS_PER_DAY
    private var lastPruneCheckMillis = 0L

    fun append(entry: TsubasaXLogEntry) {
        val redactedMessage = TsubasaXLogging.redactUri(entry.message).replace('\r', ' ').replace('\n', ' ')
        val redactedTag = TsubasaXLogging.redactUri(entry.tag).replace('\r', ' ').replace('\n', ' ')
        val line = "${entry.timestamp} [${entry.level}] $redactedTag: $redactedMessage\n"
        val rawBytes = line.toByteArray(StandardCharsets.UTF_8)
        val boundedBytes =
            if (rawBytes.size > effectiveMaxFileBytes) {
                truncateUtf8WithNewline(rawBytes, effectiveMaxFileBytes.toInt())
            } else {
                rawBytes
            }

        synchronized(lock) {
            if (!logDir.exists() && !logDir.mkdirs()) {
                return
            }
            val now = clockMillis()
            if (lastPruneCheckMillis == 0L || now - lastPruneCheckMillis >= PRUNE_INTERVAL_MILLIS) {
                pruneExpiredLocked(now)
                lastPruneCheckMillis = now
            }

            val activeFile = logFileForIndex(0)
            if (activeFile.exists() && activeFile.length() + boundedBytes.size > effectiveMaxFileBytes) {
                rotateLocked()
            }

            try {
                FileOutputStream(activeFile, true).use { stream ->
                    stream.write(boundedBytes)
                    stream.flush()
                }
                activeFile.setLastModified(now)
            } catch (_: IOException) {
                // Logging must never crash caller paths on transient storage failures.
            }
        }
    }

    fun appendRaw(
        level: String,
        tag: String,
        message: String,
    ) {
        append(
            TsubasaXLogEntry(
                timestamp = TsubasaXLogging.formatUtcTimestamp(clockMillis()),
                level = level,
                tag = tag,
                message = message,
            ),
        )
    }

    fun pruneExpired(): Int =
        synchronized(lock) {
            val now = clockMillis()
            lastPruneCheckMillis = now
            pruneExpiredLocked(now)
        }

    fun listLogFilesNewestFirst(): List<File> =
        synchronized(lock) {
            (0 until effectiveMaxFileCount)
                .map { logFileForIndex(it) }
                .filter { it.isFile && it.length() > 0L }
        }

    fun totalSizeBytes(): Long =
        synchronized(lock) {
            listLogFilesLocked().sumOf { it.length() }
        }

    fun readRecentLines(maxLines: Int): List<String> {
        if (maxLines <= 0) return emptyList()
        val files = listLogFilesNewestFirst()
        val collected = ArrayList<String>()
        for (file in files) {
            if (collected.size >= maxLines) break
            val lines =
                try {
                    file.readLines(StandardCharsets.UTF_8)
                } catch (_: IOException) {
                    emptyList()
                }
            for (idx in lines.indices.reversed()) {
                collected.add(lines[idx])
                if (collected.size >= maxLines) break
            }
        }
        collected.reverse()
        return collected
    }

    fun clear() {
        synchronized(lock) {
            for (file in listLogFilesLocked()) {
                file.delete()
            }
        }
    }

    private fun pruneExpiredLocked(nowMillis: Long): Int {
        var deleted = 0
        for (file in listLogFilesLocked()) {
            val ageMillis = nowMillis - file.lastModified()
            if (ageMillis > retentionMillis && file.delete()) {
                deleted++
            }
        }
        return deleted
    }

    private fun rotateLocked() {
        val oldest = logFileForIndex(effectiveMaxFileCount - 1)
        if (oldest.exists()) {
            oldest.delete()
        }
        for (idx in effectiveMaxFileCount - 2 downTo 0) {
            val src = logFileForIndex(idx)
            if (!src.exists()) continue
            val dst = logFileForIndex(idx + 1)
            if (dst.exists()) {
                dst.delete()
            }
            if (!src.renameTo(dst)) {
                src.copyTo(dst, overwrite = true)
                src.delete()
            }
        }
    }

    private fun listLogFilesLocked(): List<File> {
        val all = logDir.listFiles() ?: return emptyList()
        return all.filter { it.isFile && it.name.startsWith(FILE_PREFIX) && it.name.endsWith(FILE_SUFFIX) }
    }

    private fun logFileForIndex(index: Int): File = File(logDir, "$FILE_PREFIX$index$FILE_SUFFIX")

    private fun truncateUtf8WithNewline(
        bytes: ByteArray,
        limit: Int,
    ): ByteArray {
        val maxContent = (limit - 1).coerceAtLeast(0)
        var cut = maxContent
        while (cut > 0 && (bytes[cut].toInt() and 0xC0) == 0x80) {
            cut--
        }
        val out = ByteArray(cut + 1)
        System.arraycopy(bytes, 0, out, 0, cut)
        out[cut] = '\n'.code.toByte()
        return out
    }

    companion object {
        private const val FILE_PREFIX = "tsubasax-"
        private const val FILE_SUFFIX = ".log"
        private const val MIN_FILE_BYTES = 1024L
        private const val MILLIS_PER_DAY = 86_400_000L
        private const val PRUNE_INTERVAL_MILLIS = 3_600_000L
    }
}
