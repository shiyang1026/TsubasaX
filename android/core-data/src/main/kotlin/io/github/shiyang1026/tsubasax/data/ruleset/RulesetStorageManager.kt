package io.github.shiyang1026.tsubasax.data.ruleset

import io.github.shiyang1026.tsubasax.data.storage.AtomicFileWriter
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import java.io.File
import java.io.IOException

enum class RulesetHealth {
    VALID,
    ROLLED_BACK,
    CORRUPTED_NO_BACKUP,
}

sealed interface RulesetReplaceResult {
    data class Replaced(
        val file: File,
        val sizeBytes: Long,
        val backupCreated: Boolean,
    ) : RulesetReplaceResult

    data class Rejected(
        val reason: String,
    ) : RulesetReplaceResult
}

class RulesetStorageManager(
    val rulesetDir: File,
    val maxTotalBytes: Long = TsubasaConstants.MAX_RULESET_DISK_BYTES,
) {
    private val lock = Any()

    fun isValidTag(tag: String): Boolean {
        val trimmed = tag.trim()
        if (trimmed.isEmpty() || trimmed.length > MAX_TAG_LENGTH) return false
        if (trimmed.startsWith('.') || trimmed.contains("..")) return false
        return trimmed.all { c ->
            c in 'a'..'z' || c in 'A'..'Z' || c in '0'..'9' || c == '-' || c == '_' || c == '.'
        }
    }

    fun fileForTag(tag: String): File {
        require(isValidTag(tag)) { "Invalid ruleset tag: $tag" }
        return File(rulesetDir, "${tag.trim()}$SRS_SUFFIX")
    }

    fun backupFileForTag(tag: String): File {
        require(isValidTag(tag)) { "Invalid ruleset tag: $tag" }
        return File(rulesetDir, "${tag.trim()}$PREV_SUFFIX")
    }

    fun totalSizeBytes(): Long =
        synchronized(lock) {
            listManagedFilesLocked().sumOf { it.length() }
        }

    fun replaceAtomically(
        tag: String,
        payload: ByteArray,
        validator: (ByteArray) -> Boolean = { it.isNotEmpty() },
    ): RulesetReplaceResult {
        val normalizedTag = tag.trim()
        if (!isValidTag(normalizedTag)) {
            return RulesetReplaceResult.Rejected("invalid ruleset tag")
        }
        if (payload.isEmpty()) {
            return RulesetReplaceResult.Rejected("ruleset payload is empty")
        }
        if (payload.size.toLong() > maxTotalBytes) {
            return RulesetReplaceResult.Rejected("ruleset payload exceeds disk quota")
        }
        if (!validator(payload)) {
            return RulesetReplaceResult.Rejected("ruleset payload failed validation")
        }

        return synchronized(lock) {
            if (!rulesetDir.exists() && !rulesetDir.mkdirs()) {
                return@synchronized RulesetReplaceResult.Rejected("failed to create ruleset directory")
            }

            val target = File(rulesetDir, "$normalizedTag$SRS_SUFFIX")
            val prev = File(rulesetDir, "$normalizedTag$PREV_SUFFIX")

            val projected = projectedBytesAfterReplaceLocked(prev, payload.size.toLong())
            if (projected > maxTotalBytes) {
                pruneOtherBackupsLocked(excludeFile = prev, bytesNeeded = projected - maxTotalBytes)
            }
            val projectedAfterPrune = projectedBytesAfterReplaceLocked(prev, payload.size.toLong())
            val keepBackup = target.isFile && projectedAfterPrune <= maxTotalBytes
            val projectedWithoutBackup =
                totalSizeBytesLocked() -
                    (if (target.isFile) target.length() else 0L) -
                    (if (prev.isFile) prev.length() else 0L) +
                    payload.size.toLong()

            if (!keepBackup && projectedWithoutBackup > maxTotalBytes) {
                return@synchronized RulesetReplaceResult.Rejected("ruleset directory quota exceeded")
            }

            try {
                val backupCreated =
                    if (keepBackup) {
                        AtomicFileWriter.writeBytes(prev, target.readBytes())
                        true
                    } else {
                        if (prev.isFile) prev.delete()
                        false
                    }

                AtomicFileWriter.writeBytes(target, payload)
                RulesetReplaceResult.Replaced(
                    file = target,
                    sizeBytes = payload.size.toLong(),
                    backupCreated = backupCreated,
                )
            } catch (ex: IOException) {
                RulesetReplaceResult.Rejected(ex.message ?: "io error while writing ruleset")
            }
        }
    }

    fun rollback(tag: String): Boolean {
        val normalizedTag = tag.trim()
        if (!isValidTag(normalizedTag)) return false
        return synchronized(lock) {
            val target = File(rulesetDir, "$normalizedTag$SRS_SUFFIX")
            val prev = File(rulesetDir, "$normalizedTag$PREV_SUFFIX")
            if (!prev.isFile || prev.length() == 0L) {
                return@synchronized false
            }
            try {
                AtomicFileWriter.writeBytes(target, prev.readBytes())
                true
            } catch (_: IOException) {
                false
            }
        }
    }

    fun verifyOrRollback(
        tag: String,
        validator: (ByteArray) -> Boolean,
    ): RulesetHealth {
        val normalizedTag = tag.trim()
        if (!isValidTag(normalizedTag)) return RulesetHealth.CORRUPTED_NO_BACKUP
        return synchronized(lock) {
            val target = File(rulesetDir, "$normalizedTag$SRS_SUFFIX")
            if (target.isFile && isFileValid(target, validator)) {
                return@synchronized RulesetHealth.VALID
            }
            val prev = File(rulesetDir, "$normalizedTag$PREV_SUFFIX")
            if (prev.isFile && isFileValid(prev, validator)) {
                return@synchronized try {
                    AtomicFileWriter.writeBytes(target, prev.readBytes())
                    RulesetHealth.ROLLED_BACK
                } catch (_: IOException) {
                    RulesetHealth.CORRUPTED_NO_BACKUP
                }
            }
            RulesetHealth.CORRUPTED_NO_BACKUP
        }
    }

    fun deleteCustom(tag: String): Boolean {
        val normalizedTag = tag.trim()
        if (!isValidTag(normalizedTag) || normalizedTag in TsubasaConstants.BUILTIN_RULESET_TAGS) {
            return false
        }
        return synchronized(lock) {
            var deletedAny = false
            for (suffix in listOf(SRS_SUFFIX, PREV_SUFFIX, JSON_SUFFIX)) {
                val file = File(rulesetDir, "$normalizedTag$suffix")
                if (file.isFile && file.delete()) {
                    deletedAny = true
                }
            }
            deletedAny
        }
    }

    fun enforceQuota(): Long =
        synchronized(lock) {
            val files = rulesetDir.listFiles().orEmpty()
            for (file in files) {
                if (file.isFile && file.name.endsWith(".tmp")) {
                    file.delete()
                }
            }
            var currentTotal = totalSizeBytesLocked()
            if (currentTotal <= maxTotalBytes) {
                return@synchronized currentTotal
            }
            val backups =
                listManagedFilesLocked()
                    .filter { it.name.endsWith(PREV_SUFFIX) }
                    .sortedBy { it.lastModified() }
            for (backup in backups) {
                if (currentTotal <= maxTotalBytes) break
                val size = backup.length()
                if (backup.delete()) {
                    currentTotal -= size
                }
            }
            currentTotal
        }

    private fun projectedBytesAfterReplaceLocked(
        prev: File,
        newPayloadSize: Long,
    ): Long {
        val currentTotal = totalSizeBytesLocked()
        val existingPrev = if (prev.isFile) prev.length() else 0L
        // After replace: target holds newPayloadSize and prev holds previous target (replacing existingPrev).
        return currentTotal - existingPrev + newPayloadSize
    }

    private fun pruneOtherBackupsLocked(
        excludeFile: File,
        bytesNeeded: Long,
    ) {
        var freed = 0L
        val backups =
            listManagedFilesLocked()
                .filter { it.name.endsWith(PREV_SUFFIX) && it.absolutePath != excludeFile.absolutePath }
                .sortedBy { it.lastModified() }
        for (backup in backups) {
            if (freed >= bytesNeeded) break
            val size = backup.length()
            if (backup.delete()) {
                freed += size
            }
        }
    }

    private fun isFileValid(
        file: File,
        validator: (ByteArray) -> Boolean,
    ): Boolean {
        if (!file.isFile || file.length() == 0L || file.length() > maxTotalBytes) {
            return false
        }
        return try {
            validator(file.readBytes())
        } catch (_: IOException) {
            false
        }
    }

    private fun listManagedFilesLocked(): List<File> =
        rulesetDir
            .listFiles()
            .orEmpty()
            .filter { it.isFile }

    private fun totalSizeBytesLocked(): Long = listManagedFilesLocked().sumOf { it.length() }

    companion object {
        private const val MAX_TAG_LENGTH = 64
        private const val SRS_SUFFIX = ".srs"
        private const val PREV_SUFFIX = ".srs.prev"
        private const val JSON_SUFFIX = ".json"
    }
}
