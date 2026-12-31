package io.github.shiyang1026.tsubasax

import android.content.Context
import io.github.shiyang1026.tsubasax.apps.InstalledAppRepository
import io.github.shiyang1026.tsubasax.data.diagnostics.DiagnosticBundleExporter
import io.github.shiyang1026.tsubasax.data.ruleset.RulesetStorageManager
import io.github.shiyang1026.tsubasax.data.storage.SecureConfigStore
import io.github.shiyang1026.tsubasax.data.storage.TinkAndroidCryptoStreamProvider
import io.github.shiyang1026.tsubasax.data.subscription.SubscriptionFetcher
import io.github.shiyang1026.tsubasax.data.update.AppUpdateFetcher
import io.github.shiyang1026.tsubasax.logging.RollingFileLogStore
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogRingBuffer
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.vpn.AndroidVpnBridgeFactory
import io.github.shiyang1026.tsubasax.vpn.VpnRuntimeBridge
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.launch
import java.io.File

class AppContainer(
    context: Context,
) {
    val appContext: Context = context.applicationContext
    val appScope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO)

    val logRingBuffer: TsubasaXLogRingBuffer =
        TsubasaXLogRingBuffer(TsubasaConstants.LOG_RING_BUFFER_CAPACITY)

    val rollingFileLogStore: RollingFileLogStore by lazy {
        RollingFileLogStore(File(appContext.filesDir, "logs"))
    }

    val configStore: SecureConfigStore by lazy {
        SecureConfigStore(
            storageDir = File(appContext.filesDir, "config"),
            cryptoProvider = TinkAndroidCryptoStreamProvider(appContext),
            scope = appScope,
        )
    }

    val rulesetStorageManager: RulesetStorageManager by lazy {
        RulesetStorageManager(File(appContext.filesDir, "rulesets"))
    }

    val diagnosticExporter: DiagnosticBundleExporter by lazy {
        DiagnosticBundleExporter()
    }

    val subscriptionFetcher: SubscriptionFetcher by lazy {
        SubscriptionFetcher()
    }

    val appUpdateFetcher: AppUpdateFetcher by lazy {
        AppUpdateFetcher()
    }

    val installedAppRepository: InstalledAppRepository by lazy {
        InstalledAppRepository(appContext)
    }

    val vpnBridge: VpnRuntimeBridge by lazy {
        AndroidVpnBridgeFactory.create(
            context = appContext,
            rulesetDir = rulesetStorageManager.rulesetDir,
            scope = appScope,
        )
    }

    fun diagnosticsDir(): File = File(appContext.cacheDir, "diagnostics")

    fun updatesDir(): File = File(appContext.cacheDir, "updates")

    fun onTrimMemory(level: Int) {
        installedAppRepository.clearIconCache()
        appScope.launch {
            vpnBridge.tunnel.onTrimMemory(level)
        }
    }
}
