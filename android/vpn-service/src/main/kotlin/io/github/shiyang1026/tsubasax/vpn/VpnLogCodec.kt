package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import timber.log.Timber

@Serializable
private data class WireLogEntry(
    @SerialName("timestamp")
    val timestamp: String = "",
    @SerialName("level")
    val level: String = "INFO",
    @SerialName("tag")
    val tag: String = "",
    @SerialName("message")
    val message: String = "",
)

object VpnLogCodec {
    fun encode(
        entries: List<TsubasaXLogEntry>,
        limit: Int,
    ): String {
        if (limit <= 0 || entries.isEmpty()) {
            return "[]"
        }
        val sliced =
            if (entries.size > limit) {
                entries.subList(entries.size - limit, entries.size)
            } else {
                entries
            }
        val wire =
            sliced.map { entry ->
                WireLogEntry(
                    timestamp = entry.timestamp,
                    level = entry.level,
                    tag = entry.tag,
                    message = entry.message,
                )
            }
        return TsubasaJson.codec.encodeToString(wire)
    }

    fun decode(rawJson: String?): List<TsubasaXLogEntry> {
        if (rawJson.isNullOrBlank()) {
            return emptyList()
        }
        return try {
            TsubasaJson.codec.decodeFromString<List<WireLogEntry>>(rawJson).map { item ->
                TsubasaXLogEntry(
                    timestamp = item.timestamp,
                    level = item.level,
                    tag = item.tag,
                    message = item.message,
                )
            }
        } catch (_: SerializationException) {
            emptyList()
        }
    }
}

internal inline fun <reified T> decodeIpcOptional(
    raw: String?,
    logTag: String,
): T? {
    if (raw.isNullOrBlank()) return null
    return try {
        TsubasaJson.codec.decodeFromString<T>(raw)
    } catch (ex: SerializationException) {
        Timber.tag(logTag).w(ex, "failed to decode IPC payload for %s", T::class.java.simpleName)
        null
    }
}

internal inline fun <reified T> decodeIpcOrDefault(
    raw: String?,
    defaultValue: T,
    logTag: String,
): T = decodeIpcOptional<T>(raw, logTag) ?: defaultValue
