package io.github.shiyang1026.tsubasax.vpn.bridge

import android.content.Context
import io.github.shiyang1026.tsubasax.vpn.VpnStoragePaths
import timber.log.Timber
import java.util.concurrent.atomic.AtomicBoolean

object CoreBridgeProvider {
    private const val TAG = "CoreBridgeProvider"
    private val defaultBridge = ReflectiveLibTsubasaBridge()
    private val mainProcessSetupLock = Any()
    private val mainProcessSetupDone = AtomicBoolean(false)

    @Volatile
    private var runtimeOverride: CoreRuntimeBridge? = null

    @Volatile
    private var ssotOverride: CoreSsotBridge? = null

    fun runtimeBridge(): CoreRuntimeBridge = runtimeOverride ?: defaultBridge

    fun ssotBridge(): CoreSsotBridge = ssotOverride ?: defaultBridge

    fun ensureMainProcessLowMemorySetup(context: Context): Boolean {
        if (mainProcessSetupDone.get()) {
            return true
        }
        return synchronized(mainProcessSetupLock) {
            if (mainProcessSetupDone.get()) {
                return@synchronized true
            }
            val bridge = runtimeBridge()
            if (!bridge.isNativeCoreAvailable) {
                return@synchronized false
            }
            try {
                bridge.setup(VpnStoragePaths.mainProcessSetupOptions(context.applicationContext))
                mainProcessSetupDone.set(true)
                true
            } catch (ex: CoreBridgeException) {
                Timber.tag(TAG).w(ex, "failed to configure main-process Go runtime memory limits")
                false
            }
        }
    }

    fun isMainProcessSetupDone(): Boolean = mainProcessSetupDone.get()

    fun setOverridesForTesting(
        runtime: CoreRuntimeBridge? = null,
        ssot: CoreSsotBridge? = null,
    ) {
        runtimeOverride = runtime
        ssotOverride = ssot
        mainProcessSetupDone.set(false)
    }

    fun resetOverrides() {
        runtimeOverride = null
        ssotOverride = null
        mainProcessSetupDone.set(false)
    }
}
