package io.github.shiyang1026.tsubasax

import android.app.Application
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging

class TsubasaXApplication : Application() {
    lateinit var container: AppContainer
        private set

    override fun onCreate() {
        super.onCreate()
        container = AppContainer(this)
        TsubasaXLogging.init(
            isDebug = BuildConfig.DEBUG,
            ringBuffer = container.logRingBuffer,
            rollingFileStore = container.rollingFileLogStore,
        )
    }

    override fun onTrimMemory(level: Int) {
        super.onTrimMemory(level)
        if (::container.isInitialized) {
            container.onTrimMemory(level)
        }
    }
}
