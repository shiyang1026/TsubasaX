package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.SelectorSwitchRequest
import io.github.shiyang1026.tsubasax.model.SelectorSwitchResult
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import kotlinx.serialization.encodeToString
import timber.log.Timber
import java.util.Locale

class SelectorSwitchClient(
    private val invokeRoute: suspend (method: String, pathAndQuery: String, bodyJson: String) -> String,
    private val legacySelectOutbound: suspend (groupTag: String, outboundTag: String) -> Unit,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    suspend fun switchOutbound(
        groupTag: String,
        outboundTag: String,
        prewarm: Boolean = true,
        force: Boolean = false,
        timeoutMs: Int = TsubasaConstants.DEFAULT_SELECTOR_SWITCH_TIMEOUT_MS,
    ): Result<SelectorSwitchResult> =
        withContext(ioDispatcher) {
            val group = groupTag.trim()
            val target = outboundTag.trim()
            if (group.isEmpty() || target.isEmpty()) {
                return@withContext Result.failure(IllegalArgumentException("策略组与目标节点不能为空"))
            }

            Timber.tag(LOG_TAG).i(
                "event=selector_switch_started group=%s target=%s prewarm=%s force=%s timeout_ms=%d",
                group,
                target,
                prewarm,
                force,
                timeoutMs,
            )

            val requestBody =
                TsubasaJson.codec.encodeToString(
                    SelectorSwitchRequest(
                        group = group,
                        target = target,
                        prewarm = prewarm,
                        force = force,
                        timeoutMs = timeoutMs,
                    ),
                )

            try {
                val raw = invokeRoute(METHOD_POST, TsubasaConstants.SELECTOR_SWITCH_ROUTE, requestBody)
                Result.success(decodeAndLogSwitchResult(raw, group, target))
            } catch (ex: CancellationException) {
                throw ex
            } catch (ex: Exception) {
                handleSwitchException(ex, group, target, force)
            }
        }

    private fun decodeAndLogSwitchResult(
        raw: String,
        group: String,
        target: String,
    ): SelectorSwitchResult {
        val decoded = TsubasaJson.codec.decodeFromString<SelectorSwitchResult>(raw)
        val normalized =
            decoded.copy(
                group = decoded.group.ifBlank { group },
                target = decoded.target.ifBlank { target },
            )
        if (normalized.switched) {
            Timber.tag(LOG_TAG).i(
                "event=selector_switch_committed group=%s previous=%s target=%s prewarmed=%s forced=%s duration_ms=%d",
                normalized.group,
                normalized.previous,
                normalized.target,
                normalized.prewarmed,
                normalized.forced,
                normalized.durationMs,
            )
        } else {
            val safeReason = TsubasaXLogging.redactUri(normalized.reason.ifBlank { "prewarm_unreachable" })
            Timber.tag(LOG_TAG).w(
                "event=selector_switch_prewarm_failed group=%s previous=%s target=%s reason=%s",
                normalized.group,
                normalized.previous,
                normalized.target,
                safeReason,
            )
        }
        return normalized
    }

    private suspend fun handleSwitchException(
        ex: Exception,
        group: String,
        target: String,
        force: Boolean,
    ): Result<SelectorSwitchResult> {
        val safeErr = TsubasaXLogging.redactUri(ex.message ?: "切换请求失败")
        if (!isLegacyFallbackError(ex.message.orEmpty())) {
            Timber.tag(LOG_TAG).w(
                "event=selector_switch_failed group=%s target=%s err=%s",
                group,
                target,
                safeErr,
            )
            return Result.failure(IllegalStateException(safeErr))
        }

        Timber.tag(LOG_TAG).i(
            "event=selector_switch_fallback_legacy group=%s target=%s reason=%s",
            group,
            target,
            safeErr,
        )
        return try {
            legacySelectOutbound(group, target)
            Timber.tag(LOG_TAG).i(
                "event=selector_switch_committed group=%s previous= target=%s prewarmed=false forced=%s duration_ms=0",
                group,
                target,
                force,
            )
            Result.success(
                SelectorSwitchResult(
                    group = group,
                    target = target,
                    switched = true,
                    prewarmed = false,
                    forced = force,
                    reason = REASON_LEGACY_FALLBACK,
                ),
            )
        } catch (fallbackEx: CancellationException) {
            throw fallbackEx
        } catch (fallbackEx: Exception) {
            val safeFallbackErr = TsubasaXLogging.redactUri(fallbackEx.message ?: "回退切换失败")
            Timber.tag(LOG_TAG).w(
                "event=selector_switch_fallback_failed group=%s target=%s err=%s",
                group,
                target,
                safeFallbackErr,
            )
            Result.failure(IllegalStateException(safeFallbackErr))
        }
    }

    companion object {
        private const val LOG_TAG = "SelectorSwitchClient"
        private const val METHOD_POST = "POST"
        private const val REASON_LEGACY_FALLBACK = "legacy_fallback"

        private val legacyFallbackMarkers =
            listOf(
                "does not support control route",
                "unsupported control route",
                "404 page not found",
                "status 404",
                "status 405",
                "status 501",
            )

        internal fun isLegacyFallbackError(rawMessage: String): Boolean {
            val normalized = rawMessage.lowercase(Locale.ROOT)
            if (normalized.isBlank()) return false
            // A 404 with "outbound group not found" means the MBB endpoint exists but the group tag is invalid.
            if (normalized.contains("outbound group not found")) return false
            return legacyFallbackMarkers.any { normalized.contains(it) }
        }
    }
}
