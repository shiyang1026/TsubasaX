package io.github.shiyang1026.tsubasax.locale

import android.app.LocaleManager
import android.content.Context
import android.content.ContextWrapper
import android.content.res.Configuration
import android.content.res.Resources
import android.os.Build
import android.os.LocaleList
import io.github.shiyang1026.tsubasax.model.AppLanguagePreference
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import timber.log.Timber
import java.util.Locale

object AppLocaleManager {
    private const val LOG_TAG = "AppLocaleManager"

    fun applyLanguage(
        context: Context,
        languagePreference: String,
        previousLanguage: String? = null,
        emitLog: Boolean = true,
    ) {
        val normalized = AppLanguagePreference.normalize(languagePreference)
        val prevNormalized = previousLanguage?.let(AppLanguagePreference::normalize)
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            applyApi33ApplicationLocales(context, normalized)
        }
        if (emitLog && prevNormalized != normalized) {
            Timber.tag(LOG_TAG).i(
                "event=language_changed previous=%s current=%s sdk=%d",
                prevNormalized ?: TsubasaConstants.LANGUAGE_SYSTEM,
                normalized,
                Build.VERSION.SDK_INT,
            )
        }
    }

    fun wrapLocalizedContext(
        base: Context,
        languagePreference: String,
    ): Context {
        val tag = AppLanguagePreference.toBcp47Tag(languagePreference) ?: return base
        val targetLocale = Locale.forLanguageTag(tag)
        val config =
            Configuration(base.resources.configuration).apply {
                setLocale(targetLocale)
                setLocales(LocaleList(targetLocale))
            }
        val localizedResources = base.createConfigurationContext(config).resources
        // Wrap base Context so Activity unwrapping (e.g. WindowCompat / startActivity) continues to work.
        return LocalizedContextWrapper(base, localizedResources)
    }

    private fun applyApi33ApplicationLocales(
        context: Context,
        normalizedLanguage: String,
    ) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val localeManager = context.getSystemService(LocaleManager::class.java) ?: return
            val targetTag = AppLanguagePreference.toBcp47Tag(normalizedLanguage)
            val targetList =
                if (targetTag == null) {
                    LocaleList.getEmptyLocaleList()
                } else {
                    LocaleList.forLanguageTags(targetTag)
                }
            if (localeManager.applicationLocales.toLanguageTags() != targetList.toLanguageTags()) {
                localeManager.applicationLocales = targetList
            }
        }
    }

    private class LocalizedContextWrapper(
        base: Context,
        private val localizedResources: Resources,
    ) : ContextWrapper(base) {
        override fun getResources(): Resources = localizedResources
    }
}
