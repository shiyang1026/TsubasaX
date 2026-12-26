package io.github.shiyang1026.tsubasax.vpn

import android.content.Context
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppProfileRequestBuilder
import io.github.shiyang1026.tsubasax.model.AppProfileResponse
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeException
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeProvider
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreRuntimeBridge
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreSetupOptions
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreSsotBridge
import io.github.shiyang1026.tsubasax.vpn.bridge.ManagedCoreService
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException
import timber.log.Timber

class OfflineDelayProber(
    private val runtimeBridge: CoreRuntimeBridge,
    private val ssotBridge: CoreSsotBridge,
    private val setupOptionsProvider: () -> CoreSetupOptions,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    private val probeMutex = Mutex()

    @Throws(CoreBridgeException::class)
    suspend fun probeNodes(
        config: AppConfig,
        targetNodes: List<String> = emptyList(),
        testUrl: String = config.urlTestUrl.ifBlank { TsubasaConstants.DEFAULT_URL_TEST },
        timeoutMs: Int = DEFAULT_TIMEOUT_MS,
    ): Map<String, Int> =
        probeMutex.withLock {
            withContext(ioDispatcher) {
                val activeNodes = config.allActiveNodes()
                if (activeNodes.isEmpty()) {
                    return@withContext emptyMap()
                }
                val requestJson =
                    AppProfileRequestBuilder.buildDelayProbeRequestJson(
                        config = config,
                        controlAddr = "",
                        targetNodes = targetNodes,
                    )
                val profileJson = ssotBridge.buildDelayProbeProfileJson(requestJson)
                val profileResp =
                    try {
                        TsubasaJson.codec.decodeFromString<AppProfileResponse>(profileJson)
                    } catch (ex: SerializationException) {
                        throw CoreBridgeException("Failed to decode delay probe profile: ${ex.message}", ex)
                    }
                if (profileResp.configJson.isBlank()) {
                    throw CoreBridgeException("Delay probe profile returned empty config_json")
                }

                runtimeBridge.setup(setupOptionsProvider())
                var tempService: ManagedCoreService? = null
                try {
                    val svc = runtimeBridge.newService(profileResp.configJson, platform = null)
                    tempService = svc
                    svc.start()
                    val effectiveUrl = testUrl.trim().ifEmpty { TsubasaConstants.DEFAULT_URL_TEST }
                    val delaysRaw =
                        svc.urlTestGroupJson(
                            groupTag = TsubasaConstants.GROUP_DEFAULT,
                            testUrl = effectiveUrl,
                            timeoutMs = timeoutMs.coerceAtLeast(MIN_TIMEOUT_MS),
                        )
                    parseDelays(delaysRaw)
                } finally {
                    if (tempService != null) {
                        try {
                            tempService.close()
                        } catch (ex: CoreBridgeException) {
                            Timber.tag(TAG).w(ex, "failed to close temporary offline delay probe service")
                        }
                    }
                    runtimeBridge.freeOSMemory()
                }
            }
        }

    private fun parseDelays(rawJson: String): Map<String, Int> {
        if (rawJson.isBlank()) return emptyMap()
        return try {
            TsubasaJson.codec.decodeFromString<Map<String, Int>>(rawJson)
        } catch (ex: SerializationException) {
            throw CoreBridgeException("Failed to decode URL-test delays JSON: ${ex.message}", ex)
        }
    }

    companion object {
        private const val TAG = "OfflineDelayProber"
        private const val DEFAULT_TIMEOUT_MS = 5000
        private const val MIN_TIMEOUT_MS = 500

        fun create(context: Context): OfflineDelayProber {
            val appContext = context.applicationContext
            return OfflineDelayProber(
                runtimeBridge = CoreBridgeProvider.runtimeBridge(),
                ssotBridge = CoreBridgeProvider.ssotBridge(),
                setupOptionsProvider = { VpnStoragePaths.defaultSetupOptions(appContext) },
            )
        }
    }
}
