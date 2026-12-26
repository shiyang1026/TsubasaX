package io.github.shiyang1026.tsubasax.vpn

import android.net.VpnService
import android.os.ParcelFileDescriptor
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreBridgeException
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreInterfaceUpdateListener
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreNetworkInterface
import io.github.shiyang1026.tsubasax.vpn.bridge.CorePlatformAdapter
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreTunOptions
import timber.log.Timber

internal class VpnPlatformBridge(
    private val selfPackageName: String,
    private val protectSocket: (Int) -> Boolean,
    private val createBuilder: () -> VpnService.Builder,
    private val onTunDescriptorOpened: (ParcelFileDescriptor) -> Unit,
    private val networkMonitor: DefaultNetworkMonitor,
) : CorePlatformAdapter {
    override fun usePlatformAutoDetectInterfaceControl(): Boolean = true

    override fun autoDetectInterfaceControl(fd: Int) {
        if (!protectSocket(fd)) {
            Timber.tag(TAG).e("VpnService.protect failed for fd=%d", fd)
            throw CoreBridgeException("VpnService.protect($fd) returned false")
        }
    }

    override fun openTun(options: CoreTunOptions): Int {
        val builder = createBuilder()
        VpnBuilderConfigurator.configure(
            target = AndroidVpnBuilderTarget(builder),
            options = options,
            selfPackageName = selfPackageName,
            onPackageNotFound = { missingPkg ->
                Timber.tag(TAG).w("per-app package not installed, skipping: %s", missingPkg)
            },
        )
        val established =
            builder.establish()
                ?: throw CoreBridgeException("VpnService.Builder.establish() returned null")
        onTunDescriptorOpened(established)
        return established.fd
    }

    override fun startDefaultInterfaceMonitor(listener: CoreInterfaceUpdateListener) {
        networkMonitor.start(listener)
    }

    override fun closeDefaultInterfaceMonitor(listener: CoreInterfaceUpdateListener) {
        networkMonitor.stop()
    }

    override fun getInterfaces(): List<CoreNetworkInterface> = networkMonitor.enumeratePhysicalInterfaces()

    override fun writeLog(
        level: Int,
        message: String,
    ) {
        val redacted = TsubasaXLogging.redactUri(message)
        when {
            level <= GO_LOG_LEVEL_ERROR -> Timber.tag(GO_LOG_TAG).e("%s", redacted)
            level == GO_LOG_LEVEL_WARN -> Timber.tag(GO_LOG_TAG).w("%s", redacted)
            level == GO_LOG_LEVEL_INFO -> Timber.tag(GO_LOG_TAG).i("%s", redacted)
            else -> Timber.tag(GO_LOG_TAG).d("%s", redacted)
        }
    }

    companion object {
        private const val TAG = "VpnPlatformBridge"
        private const val GO_LOG_TAG = "GoCore"
        private const val GO_LOG_LEVEL_ERROR = 2
        private const val GO_LOG_LEVEL_WARN = 3
        private const val GO_LOG_LEVEL_INFO = 4
    }
}
