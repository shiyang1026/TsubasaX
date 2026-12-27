package io.github.shiyang1026.tsubasax.model

import java.util.Locale

object AppLanguagePreference {
    val SUPPORTED_TAGS: List<String> =
        listOf(
            TsubasaConstants.LANGUAGE_SYSTEM,
            TsubasaConstants.LANGUAGE_ZH_CN,
            TsubasaConstants.LANGUAGE_EN,
            TsubasaConstants.LANGUAGE_JA,
        )

    fun normalize(raw: String?): String {
        val cleaned =
            raw
                ?.trim()
                .orEmpty()
                .replace('_', '-')
                .lowercase(Locale.ROOT)
        return when {
            cleaned.isEmpty() || cleaned == "system" || cleaned == "auto" -> TsubasaConstants.LANGUAGE_SYSTEM
            cleaned == "zh" || cleaned.startsWith("zh-") -> TsubasaConstants.LANGUAGE_ZH_CN
            cleaned == "en" || cleaned.startsWith("en-") -> TsubasaConstants.LANGUAGE_EN
            cleaned == "ja" || cleaned.startsWith("ja-") -> TsubasaConstants.LANGUAGE_JA
            else -> TsubasaConstants.LANGUAGE_SYSTEM
        }
    }

    fun toBcp47Tag(preference: String): String? =
        when (normalize(preference)) {
            TsubasaConstants.LANGUAGE_ZH_CN -> "zh-Hans"
            TsubasaConstants.LANGUAGE_EN -> "en"
            TsubasaConstants.LANGUAGE_JA -> "ja"
            else -> null
        }
}
