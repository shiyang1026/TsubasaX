package io.github.shiyang1026.tsubasax.logging

internal object MeshCredentialRedactor {
    private val secretPrefixes =
        listOf(
            "tsubasa-owner:",
            "tsubasa-join:",
            "tsubasa-share:",
            "txlan_",
        )

    fun redact(raw: String): String {
        if (raw.indexOf("tsubasa-", ignoreCase = true) < 0 &&
            raw.indexOf("txlan_", ignoreCase = true) < 0
        ) {
            return raw
        }

        var out: StringBuilder? = null
        var cursor = 0

        while (cursor < raw.length) {
            val match = findEarliestPrefix(raw, cursor) ?: break
            val valStart = match.first + match.second.length
            if (raw.startsWith(TsubasaXLogging.REDACTED_PLACEHOLDER, startIndex = valStart)) {
                val valEnd = valStart + TsubasaXLogging.REDACTED_PLACEHOLDER.length
                out?.append(raw, cursor, valEnd)
                cursor = valEnd
            } else {
                val valEnd = findMeshTokenEnd(raw, valStart)
                if (valEnd > valStart) {
                    if (out == null) {
                        out = StringBuilder(raw.length + 16).append(raw, 0, valStart)
                    } else {
                        out.append(raw, cursor, valStart)
                    }
                    out.append(TsubasaXLogging.REDACTED_PLACEHOLDER)
                    cursor = valEnd
                } else {
                    out?.append(raw, cursor, valStart)
                    cursor = valStart
                }
            }
        }

        val result = out ?: return raw
        result.append(raw, cursor, raw.length)
        return result.toString()
    }

    private fun findEarliestPrefix(
        raw: String,
        cursor: Int,
    ): Pair<Int, String>? {
        var bestIdx = -1
        var bestPrefix = ""
        for (prefix in secretPrefixes) {
            val idx = raw.indexOf(prefix, startIndex = cursor, ignoreCase = true)
            if (idx >= 0 && (bestIdx < 0 || idx < bestIdx)) {
                bestIdx = idx
                bestPrefix = prefix
            }
        }
        return if (bestIdx >= 0) bestIdx to bestPrefix else null
    }

    private fun findMeshTokenEnd(
        raw: String,
        start: Int,
    ): Int {
        var end = start
        while (end < raw.length && !isMeshTokenDelimiter(raw[end])) {
            end++
        }
        return end
    }

    private fun isMeshTokenDelimiter(c: Char): Boolean = c.code <= 0x20 || c.code == 0x7F || c in MESH_TOKEN_DELIMITERS

    private const val MESH_TOKEN_DELIMITERS = "\"'<>`,;)]}"
}
