package io.github.shiyang1026.tsubasax.vpn

import android.os.RemoteCallbackList
import android.os.RemoteException
import timber.log.Timber

internal class VpnCallbackBroadcaster {
    private val callbacks = RemoteCallbackList<ITsubasaVpnCallback>()

    // RemoteCallbackList decrements registeredCallbackCount automatically via binderDied when UI dies.
    fun hasActiveCallbacks(): Boolean = callbacks.registeredCallbackCount > 0

    fun register(callback: ITsubasaVpnCallback?) {
        if (callback != null) {
            callbacks.register(callback)
        }
    }

    fun unregister(callback: ITsubasaVpnCallback?) {
        if (callback != null) {
            callbacks.unregister(callback)
        }
    }

    fun broadcastState(snapshot: VpnServiceSnapshot) {
        forEachCallback("onStateChanged") { cb ->
            cb.onStateChanged(
                snapshot.state.code,
                snapshot.activeNodeName,
                snapshot.outboundMode,
                snapshot.connectedSinceEpochMs,
                snapshot.lastError,
            )
        }
    }

    fun broadcastTelemetry(
        statusSnapshotJson: String,
        uploadSpeedBps: Long,
        downloadSpeedBps: Long,
    ) {
        forEachCallback("onTelemetryUpdated") { cb ->
            cb.onTelemetryUpdated(statusSnapshotJson, uploadSpeedBps, downloadSpeedBps)
        }
    }

    fun broadcastVpnRevoked() {
        forEachCallback("onVpnRevoked") { cb ->
            cb.onVpnRevoked()
        }
    }

    fun kill() {
        callbacks.kill()
    }

    private inline fun forEachCallback(
        eventName: String,
        action: (ITsubasaVpnCallback) -> Unit,
    ) {
        val count = callbacks.beginBroadcast()
        try {
            for (i in 0 until count) {
                try {
                    action(callbacks.getBroadcastItem(i))
                } catch (ex: RemoteException) {
                    Timber.tag(TAG).w(ex, "callback %s failed", eventName)
                }
            }
        } finally {
            callbacks.finishBroadcast()
        }
    }

    companion object {
        private const val TAG = "VpnCallbackBroadcaster"
    }
}
