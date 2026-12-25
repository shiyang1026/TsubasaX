package io.github.shiyang1026.tsubasax.logging

import android.util.Log
import timber.log.Timber
import java.text.SimpleDateFormat
import java.util.Date
import java.util.Locale
import java.util.TimeZone

object TsubasaXLogging {
    const val REDACTED_PLACEHOLDER = "[REDACTED]"

    object Field {
        const val COMPONENT = "component"
        const val EVENT = "event"
        const val NODE_ID = "node_id"
        const val CONN_ID = "conn_id"
        const val INBOUND = "inbound"
        const val OUTBOUND = "outbound"
        const val RULE = "rule"
        const val MODE = "mode"
        const val ERR = "err"
    }

    private val sensitiveKeyTokens = setOf(
        "password", "passwd", "pwd", "psk", "token", "secret",
        "authorization", "credential", "credentials", "apikey",
        "privatekey", "passphrase", "cookie", "via",
    )

    private val utcFormat = object : ThreadLocal<SimpleDateFormat>() {
        override fun initialValue(): SimpleDateFormat =
            SimpleDateFormat("yyyy-MM-dd'T'HH:mm:ss.SSS'Z'", Locale.US).apply {
                timeZone = TimeZone.getTimeZone("UTC")
            }
    }

    fun init(isDebug: Boolean, ringBuffer: TsubasaXLogRingBuffer) {
        Timber.uprootAll()
        if (isDebug) {
            Timber.plant(RedactingDebugTree())
        }
        Timber.plant(RingBufferTree(ringBuffer))
    }

    fun isSensitiveKey(key: String): Boolean {
        val trimmed = key.trim()
        if (trimmed.isEmpty()) return false
        val tokens = splitIdentifierTokens(trimmed)
        if (tokens.isEmpty()) return false

        val joined = StringBuilder()
        for (i in tokens.indices) {
            val tok = tokens[i]
            if (tok in sensitiveKeyTokens) return true
            if (i > 0 && (tokens[i - 1] + tok) in sensitiveKeyTokens) return true
            joined.append(tok)
        }
        return joined.toString() in sensitiveKeyTokens
    }

    private fun splitIdentifierTokens(raw: String): List<String> {
        val tokens = mutableListOf<String>()
        val cur = StringBuilder()

        fun flush() {
            if (cur.isEmpty()) return
            tokens.add(cur.toString().lowercase(Locale.US))
            cur.setLength(0)
        }

        for (i in raw.indices) {
            val c = raw[i]
            if (c == '_' || c == '-' || c == '.' || c.isWhitespace()) {
                flush()
                continue
            }
            if (cur.isNotEmpty() && c.isUpperCase()) {
                val prev = raw[i - 1]
                val nextIsLower = i + 1 < raw.length && raw[i + 1].isLowerCase()
                if (prev.isLowerCase() || prev.isDigit() || (prev.isUpperCase() && nextIsLower)) {
                    flush()
                }
            }
            cur.append(c)
        }
        flush()
        return tokens
    }

    fun redactUri(raw: String): String {
        if (!raw.contains("://")) return raw

        val out = StringBuilder()
        var changed = false
        var cursor = 0

        while (cursor < raw.length) {
            val sepPos = raw.indexOf("://", cursor)
            if (sepPos < 0) break

            val schemeStart = findSchemeStart(raw, sepPos)
            if (schemeStart < cursor || schemeStart == sepPos) {
                cursor = sepPos + 3
                continue
            }

            val uriEnd = findUriEnd(raw, sepPos + 3)
            val candidate = raw.substring(schemeStart, uriEnd)
            val redacted = redactSingleUri(candidate)
            if (redacted != null) {
                if (changed) {
                    out.append(raw, cursor, schemeStart)
                } else {
                    out.ensureCapacity(raw.length + 16)
                    out.append(raw, 0, schemeStart)
                    changed = true
                }
                out.append(redacted)
                cursor = uriEnd
                continue
            }

            if (changed) {
                out.append(raw, cursor, uriEnd)
            }
            cursor = uriEnd
        }

        if (!changed) return raw
        out.append(raw, cursor, raw.length)
        return out.toString()
    }

    private fun findSchemeStart(raw: String, sepPos: Int): Int {
        var start = sepPos
        while (start > 0 && isSchemeChar(raw[start - 1])) {
            start--
        }
        while (start < sepPos && !isAsciiAlpha(raw[start])) {
            start++
        }
        return start
    }

    private fun findUriEnd(raw: String, afterSep: Int): Int {
        var end = afterSep
        while (end < raw.length) {
            val c = raw[end]
            if (c.code <= 0x20 || c.code == 0x7F || c == '"' || c == '\'' || c == '<' || c == '>' || c == '`') {
                break
            }
            end++
        }
        while (end > afterSep) {
            when (raw[end - 1]) {
                ',', '.', ')', ']', '}', ';', ':' -> end--
                else -> return end
            }
        }
        return end
    }

    private fun isAsciiAlpha(c: Char): Boolean = c in 'a'..'z' || c in 'A'..'Z'

    private fun isSchemeChar(c: Char): Boolean =
        isAsciiAlpha(c) || c in '0'..'9' || c == '+' || c == '-' || c == '.'

    private fun redactSingleUri(uri: String): String? {
        val sepIdx = uri.indexOf("://")
        if (sepIdx < 0) return null

        val schemePrefix = uri.substring(0, sepIdx + 3)
        val rest = uri.substring(sepIdx + 3)

        val fragIdx = rest.indexOf('#')
        val withoutFrag = if (fragIdx >= 0) rest.substring(0, fragIdx) else rest
        val frag = if (fragIdx >= 0) rest.substring(fragIdx) else ""

        val queryIdx = withoutFrag.indexOf('?')
        val beforeQuery = if (queryIdx >= 0) withoutFrag.substring(0, queryIdx) else withoutFrag
        val query = if (queryIdx >= 0) withoutFrag.substring(queryIdx + 1) else null

        val pathIdx = beforeQuery.indexOf('/')
        val authority = if (pathIdx >= 0) beforeQuery.substring(0, pathIdx) else beforeQuery
        val path = if (pathIdx >= 0) beforeQuery.substring(pathIdx) else ""

        var changed = false
        val atIdx = authority.lastIndexOf('@')
        val newAuthority = if (atIdx >= 0) {
            changed = true
            "$REDACTED_PLACEHOLDER@${authority.substring(atIdx + 1)}"
        } else {
            authority
        }

        val newPath = if (path.contains("://")) {
            val scrubbed = redactUri(path)
            if (scrubbed != path) changed = true
            scrubbed
        } else {
            path
        }

        val newQuery = query?.let { q ->
            val scrubbed = redactQueryString(q)
            if (scrubbed != null) {
                changed = true
                scrubbed
            } else {
                q
            }
        }

        val newFrag = if (frag.contains("://")) {
            val scrubbed = redactUri(frag)
            if (scrubbed != frag) changed = true
            scrubbed
        } else {
            frag
        }

        if (!changed) return null
        return buildString(uri.length + 16) {
            append(schemePrefix)
            append(newAuthority)
            append(newPath)
            if (newQuery != null) {
                append('?')
                append(newQuery)
            }
            append(newFrag)
        }
    }

    private fun redactQueryString(query: String): String? {
        val out = StringBuilder()
        var changed = false
        var start = 0

        while (start <= query.length) {
            var end = start
            while (end < query.length && query[end] != '&' && query[end] != ';') {
                end++
            }
            val pair = query.substring(start, end)
            val eqIdx = pair.indexOf('=')
            if (eqIdx >= 0) {
                val key = pair.substring(0, eqIdx)
                val value = pair.substring(eqIdx + 1)
                if (isSensitiveKey(key)) {
                    if (!changed) {
                        out.ensureCapacity(query.length + 16)
                        out.append(query, 0, start)
                        changed = true
                    }
                    out.append(key).append('=').append(REDACTED_PLACEHOLDER)
                } else if (value.contains("://")) {
                    val scrubbedVal = redactUri(value)
                    if (scrubbedVal != value) {
                        if (!changed) {
                            out.ensureCapacity(query.length + 16)
                            out.append(query, 0, start)
                            changed = true
                        }
                        out.append(key).append('=').append(scrubbedVal)
                    } else if (changed) {
                        out.append(pair)
                    }
                } else if (changed) {
                    out.append(pair)
                }
            } else if (pair.contains("://")) {
                val scrubbedPair = redactUri(pair)
                if (scrubbedPair != pair) {
                    if (!changed) {
                        out.ensureCapacity(query.length + 16)
                        out.append(query, 0, start)
                        changed = true
                    }
                    out.append(scrubbedPair)
                } else if (changed) {
                    out.append(pair)
                }
            } else if (changed) {
                out.append(pair)
            }

            if (end >= query.length) break
            if (changed) out.append(query[end])
            start = end + 1
        }
        return if (changed) out.toString() else null
    }

    internal fun formatUtcTimestamp(epochMillis: Long): String =
        utcFormat.get()?.format(Date(epochMillis)) ?: epochMillis.toString()
}

data class TsubasaXLogEntry(
    val timestamp: String,
    val level: String,
    val tag: String,
    val message: String,
)

class TsubasaXLogRingBuffer(capacity: Int) {
    private val maxEntries = capacity.coerceAtLeast(1)
    private val entries = ArrayDeque<TsubasaXLogEntry>(maxEntries)

    @Synchronized
    fun append(entry: TsubasaXLogEntry) {
        while (entries.size >= maxEntries) {
            entries.removeFirst()
        }
        entries.addLast(entry)
    }

    @Synchronized
    fun snapshot(): List<TsubasaXLogEntry> = entries.toList()
}

// Timber.Tree.prepareLog already appends throwable stack traces into message; pass null throwable to avoid raw leaks.
private class RedactingDebugTree : Timber.DebugTree() {
    override fun log(priority: Int, tag: String?, message: String, t: Throwable?) {
        super.log(priority, tag, TsubasaXLogging.redactUri(message), null)
    }
}

private class RingBufferTree(
    private val buffer: TsubasaXLogRingBuffer,
) : Timber.DebugTree() {
    override fun log(priority: Int, tag: String?, message: String, t: Throwable?) {
        val level = when (priority) {
            Log.VERBOSE, Log.DEBUG -> "DEBUG"
            Log.INFO -> "INFO"
            Log.WARN -> "WARN"
            Log.ERROR, Log.ASSERT -> "ERROR"
            else -> "INFO"
        }
        buffer.append(
            TsubasaXLogEntry(
                timestamp = TsubasaXLogging.formatUtcTimestamp(System.currentTimeMillis()),
                level = level,
                tag = tag ?: "tsubasax-android",
                message = TsubasaXLogging.redactUri(message),
            )
        )
    }
}
