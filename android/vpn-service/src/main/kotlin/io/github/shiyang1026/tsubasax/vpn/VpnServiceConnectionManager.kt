package io.github.shiyang1026.tsubasax.vpn

import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.IBinder
import android.os.RemoteException
import kotlinx.coroutines.CompletableDeferred
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.TimeoutCancellationException
import kotlinx.coroutines.delay
import kotlinx.coroutines.launch
import kotlinx.coroutines.withTimeout
import timber.log.Timber
import java.io.IOException

internal class VpnServiceConnectionManager(
    private val appContext: Context,
    private val scope: CoroutineScope,
    private val remoteCallback: ITsubasaVpnCallback,
    private val onConnected: (ITsubasaVpnService) -> Unit,
    private val onDisconnected: () -> Unit,
) {
    private val bindLock = Any()

    @Volatile
    private var service: ITsubasaVpnService? = null

    @Volatile
    private var shouldStayBound = false

    @Volatile
    private var bindInProgress = false

    private var bindSignal: CompletableDeferred<ITsubasaVpnService> = CompletableDeferred()

    private val connection =
        object : ServiceConnection {
            override fun onServiceConnected(
                name: ComponentName?,
                binder: IBinder?,
            ) {
                val proxy = ITsubasaVpnService.Stub.asInterface(binder) ?: return
                synchronized(bindLock) {
                    service = proxy
                    bindInProgress = false
                    if (!bindSignal.isCompleted) {
                        bindSignal.complete(proxy)
                    }
                }
                try {
                    proxy.registerCallback(remoteCallback)
                } catch (ex: RemoteException) {
                    Timber.tag(TAG).w(ex, "registerCallback failed onServiceConnected")
                }
                onConnected(proxy)
            }

            override fun onServiceDisconnected(name: ComponentName?) {
                handleDisconnect()
            }

            override fun onBindingDied(name: ComponentName?) {
                handleDisconnect()
            }
        }

    fun currentService(): ITsubasaVpnService? = service

    fun bind() {
        synchronized(bindLock) {
            shouldStayBound = true
            if (service != null || bindInProgress) {
                return
            }
            if (bindSignal.isCompleted) {
                bindSignal = CompletableDeferred()
            }
            bindInProgress = true
        }
        val bindIntent =
            Intent(appContext, TsubasaVpnService::class.java).apply {
                action = VpnServiceContract.ACTION_BIND_CONTROL
            }
        val requested = appContext.bindService(bindIntent, connection, Context.BIND_AUTO_CREATE)
        if (!requested) {
            val failedSignal =
                synchronized(bindLock) {
                    bindInProgress = false
                    bindSignal
                }
            failedSignal.completeExceptionally(IOException("Unable to bind TsubasaVpnService"))
            Timber.tag(TAG).w("bindService returned false for TsubasaVpnService")
        }
    }

    fun unbind() {
        val currentService: ITsubasaVpnService?
        val wasBound: Boolean
        synchronized(bindLock) {
            shouldStayBound = false
            currentService = service
            wasBound = service != null || bindInProgress
            service = null
            bindInProgress = false
        }
        if (currentService != null) {
            try {
                currentService.unregisterCallback(remoteCallback)
            } catch (ex: RemoteException) {
                Timber.tag(TAG).w(ex, "unregisterCallback failed during unbind")
            }
        }
        if (wasBound) {
            try {
                appContext.unbindService(connection)
            } catch (ex: IllegalArgumentException) {
                Timber.tag(TAG).w(ex, "service connection was not registered")
            }
        }
        onDisconnected()
    }

    suspend fun ensureBound(): ITsubasaVpnService {
        service?.let { return it }
        bind()
        val deferred = synchronized(bindLock) { bindSignal }
        return try {
            withTimeout(BIND_TIMEOUT_MS) {
                deferred.await()
            }
        } catch (ex: TimeoutCancellationException) {
            throw IOException("Timed out binding TsubasaVpnService", ex)
        }
    }

    private fun handleDisconnect() {
        synchronized(bindLock) {
            service = null
            bindInProgress = false
            if (bindSignal.isCompleted) {
                bindSignal = CompletableDeferred()
            }
        }
        onDisconnected()
        if (shouldStayBound) {
            scope.launch {
                delay(RECONNECT_DELAY_MS)
                if (shouldStayBound && service == null) {
                    bind()
                }
            }
        }
    }

    companion object {
        private const val TAG = "VpnServiceConnMgr"
        private const val BIND_TIMEOUT_MS = 5000L
        private const val RECONNECT_DELAY_MS = 1000L
    }
}
