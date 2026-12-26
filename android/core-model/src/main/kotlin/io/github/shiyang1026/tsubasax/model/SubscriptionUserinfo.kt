package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import java.util.Locale

@Serializable
data class SubscriptionUserinfo(
    @SerialName("upload")
    val uploadBytes: Long? = null,
    @SerialName("download")
    val downloadBytes: Long? = null,
    @SerialName("total")
    val totalBytes: Long? = null,
    @SerialName("expire")
    val expireEpochSeconds: Long? = null,
) {
    val usedBytes: Long?
        get() =
            if (uploadBytes == null && downloadBytes == null) {
                null
            } else {
                (uploadBytes ?: 0L).coerceAtLeast(0L) + (downloadBytes ?: 0L).coerceAtLeast(0L)
            }

    val remainingBytes: Long?
        get() {
            val total = totalBytes ?: return null
            val used = usedBytes ?: 0L
            return (total - used).coerceAtLeast(0L)
        }

    val usageRatio: Double?
        get() {
            val total = totalBytes?.takeIf { it > 0L } ?: return null
            val used = usedBytes ?: 0L
            return (used.toDouble() / total.toDouble()).coerceIn(0.0, 1.0)
        }

    fun isExpired(nowEpochSeconds: Long): Boolean {
        val expire = expireEpochSeconds ?: return false
        return expire > 0L && nowEpochSeconds >= expire
    }
}

object SubscriptionUserinfoParser {
    fun parse(headerValue: String?): SubscriptionUserinfo? {
        val raw = headerValue?.trim().orEmpty()
        if (raw.isEmpty()) return null

        var upload: Long? = null
        var download: Long? = null
        var total: Long? = null
        var expire: Long? = null

        for (segment in raw.split(';', ',')) {
            val entry = parseSegment(segment) ?: continue
            when (entry.first) {
                "upload" -> upload = entry.second
                "download" -> download = entry.second
                "total" -> total = entry.second
                "expire" -> expire = entry.second.takeIf { it > 0L }
            }
        }

        if (upload == null && download == null && total == null && expire == null) {
            return null
        }
        return SubscriptionUserinfo(
            uploadBytes = upload,
            downloadBytes = download,
            totalBytes = total,
            expireEpochSeconds = expire,
        )
    }

    private fun parseSegment(segment: String): Pair<String, Long>? {
        val trimmed = segment.trim()
        val eqIdx = trimmed.indexOf('=')
        if (eqIdx <= 0 || eqIdx == trimmed.lastIndex) return null
        val key = trimmed.substring(0, eqIdx).trim().lowercase(Locale.US)
        val parsed = parseNonNegativeLong(trimmed.substring(eqIdx + 1).trim()) ?: return null
        return key to parsed
    }

    private fun parseNonNegativeLong(raw: String): Long? {
        if (raw.isEmpty()) return null
        raw.toLongOrNull()?.let { direct ->
            return direct.takeIf { it >= 0L }
        }
        val asDouble = raw.toDoubleOrNull() ?: return null
        if (!asDouble.isFinite() || asDouble < 0.0 || asDouble > Long.MAX_VALUE.toDouble()) {
            return null
        }
        return asDouble.toLong()
    }
}
