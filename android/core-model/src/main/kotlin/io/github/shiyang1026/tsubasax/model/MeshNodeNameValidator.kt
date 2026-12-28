package io.github.shiyang1026.tsubasax.model

import java.util.Locale

enum class MeshNodeNameError {
    EMPTY,
    TOO_LONG,
    INVALID_CHAR,
    LEADING_OR_TRAILING_HYPHEN,
}

data class MeshNodeNameValidation(
    val isValid: Boolean,
    val error: MeshNodeNameError? = null,
    val suggestion: String? = null,
)

object MeshNodeNameValidator {
    const val MAX_LENGTH = 63
    const val DEFAULT_ANDROID_MAX_LENGTH = 24
    const val DEFAULT_ANDROID_FALLBACK = "android"
    const val DEFAULT_FALLBACK = "machine"

    fun isValid(name: String): Boolean =
        name.length in 1..MAX_LENGTH &&
            name.first() != '-' &&
            name.last() != '-' &&
            name.all(::isAllowedChar)

    fun validate(
        raw: String,
        fallback: String = DEFAULT_ANDROID_FALLBACK,
    ): MeshNodeNameValidation {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) {
            return MeshNodeNameValidation(
                isValid = false,
                error = MeshNodeNameError.EMPTY,
                suggestion = safeFallback(fallback),
            )
        }
        if (isValid(trimmed)) {
            return MeshNodeNameValidation(isValid = true)
        }
        val hasInvalidChar = trimmed.any { !isAllowedChar(it) }
        val error =
            when {
                hasInvalidChar -> MeshNodeNameError.INVALID_CHAR
                trimmed.length > MAX_LENGTH -> MeshNodeNameError.TOO_LONG
                trimmed.first() == '-' || trimmed.last() == '-' -> MeshNodeNameError.LEADING_OR_TRAILING_HYPHEN
                else -> MeshNodeNameError.INVALID_CHAR
            }
        return MeshNodeNameValidation(
            isValid = false,
            error = error,
            suggestion = normalize(raw = trimmed, fallback = fallback),
        )
    }

    fun normalize(
        raw: String,
        fallback: String = DEFAULT_ANDROID_FALLBACK,
        stripFqdn: Boolean = false,
        maxLength: Int = MAX_LENGTH,
    ): String {
        val limit = maxLength.coerceIn(1, MAX_LENGTH)
        var source = raw.trim()
        if (stripFqdn) {
            val dotIdx = source.indexOf('.')
            if (dotIdx >= 0) {
                source = source.substring(0, dotIdx)
            }
        }
        val lowered = source.lowercase(Locale.ROOT)
        val collapsed = StringBuilder(lowered.length)
        var lastWasHyphen = false
        for (ch in lowered) {
            if (isAsciiLowerOrDigit(ch)) {
                collapsed.append(ch)
                lastWasHyphen = false
            } else if (!lastWasHyphen) {
                collapsed.append('-')
                lastWasHyphen = true
            }
        }
        val cleaned =
            collapsed
                .toString()
                .trim('-')
                .take(limit)
                .trimEnd('-')
        return cleaned.ifEmpty { safeFallback(fallback) }
    }

    private fun isAllowedChar(ch: Char): Boolean = isAsciiLowerOrDigit(ch) || ch == '-'

    private fun isAsciiLowerOrDigit(ch: Char): Boolean = ch in 'a'..'z' || ch in '0'..'9'

    private fun safeFallback(fallback: String): String {
        val trimmed = fallback.trim()
        return if (isValid(trimmed)) trimmed else DEFAULT_FALLBACK
    }
}
