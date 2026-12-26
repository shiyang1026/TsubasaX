package io.github.shiyang1026.tsubasax.vpn

import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.net.VpnService
import android.os.Build
import android.service.quicksettings.Tile
import android.service.quicksettings.TileService
import androidx.core.content.ContextCompat
import timber.log.Timber
import java.io.File

class TsubasaTileService : TileService() {
    override fun onStartListening() {
        super.onStartListening()
        syncTileUi()
    }

    override fun onClick() {
        super.onClick()
        unlockAndRun {
            handleTileAction()
        }
    }

    private fun handleTileAction() {
        val store = RuntimeConfigStore.forContext(applicationContext)
        val marker = store.readStateMarker()
        val effectiveState = resolveLiveTunnelState(marker)

        if (effectiveState.isActiveOrTransitioning) {
            val stopIntent =
                Intent(applicationContext, TsubasaVpnService::class.java).apply {
                    action = VpnServiceContract.ACTION_STOP
                }
            val stopped =
                try {
                    startService(stopIntent)
                    true
                } catch (ex: IllegalStateException) {
                    Timber.tag(TAG).w(ex, "stale VPN state on ACTION_STOP; falling back to start path")
                    false
                }
            if (stopped) {
                syncTileUi(overrideState = VpnTunnelState.DISCONNECTING)
                return
            }
        }

        val prepareIntent = VpnService.prepare(applicationContext)
        if (prepareIntent == null && store.hasLaunchConfig()) {
            val startIntent =
                Intent(applicationContext, TsubasaVpnService::class.java).apply {
                    action = VpnServiceContract.ACTION_START
                }
            ContextCompat.startForegroundService(applicationContext, startIntent)
            syncTileUi(overrideState = VpnTunnelState.CONNECTING)
            return
        }

        launchAuthorizationActivity()
    }

    private fun launchAuthorizationActivity() {
        val authIntent =
            Intent(VpnServiceContract.ACTION_VPN_AUTHORIZE_AND_START).apply {
                setPackage(packageName)
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK or Intent.FLAG_ACTIVITY_SINGLE_TOP)
            }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            val pendingIntent =
                PendingIntent.getActivity(
                    this,
                    REQUEST_CODE_TILE_AUTH,
                    authIntent,
                    PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
                )
            startActivityAndCollapse(pendingIntent)
        } else {
            @Suppress("DEPRECATION")
            startActivityAndCollapse(authIntent)
        }
    }

    private fun syncTileUi(overrideState: VpnTunnelState? = null) {
        val tile = qsTile ?: return
        val marker = RuntimeConfigStore.forContext(applicationContext).readStateMarker()
        val state = overrideState ?: resolveLiveTunnelState(marker)

        tile.label = getString(R.string.tsubasa_tile_label)
        tile.state =
            when (state) {
                VpnTunnelState.CONNECTED,
                VpnTunnelState.CONNECTING,
                -> Tile.STATE_ACTIVE

                VpnTunnelState.DISCONNECTING,
                VpnTunnelState.DISCONNECTED,
                VpnTunnelState.ERROR,
                -> Tile.STATE_INACTIVE
            }

        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            tile.subtitle =
                when (state) {
                    VpnTunnelState.CONNECTED ->
                        marker.activeNodeName.ifBlank { getString(R.string.tsubasa_tile_state_connected) }

                    VpnTunnelState.CONNECTING -> getString(R.string.tsubasa_tile_state_connecting)
                    else -> getString(R.string.tsubasa_tile_state_disconnected)
                }
        }
        tile.updateTile()
    }

    private fun resolveLiveTunnelState(marker: RuntimeStateMarker): VpnTunnelState {
        val recorded = VpnTunnelState.fromCode(marker.stateCode)
        if (!recorded.isActiveOrTransitioning) {
            return recorded
        }
        val pidAlive = marker.processId > 0 && isProcessAlive(marker.processId)
        val hasVpnTransport = hasActiveVpnTransport()
        val isLive =
            when (recorded) {
                VpnTunnelState.CONNECTED -> pidAlive && hasVpnTransport
                VpnTunnelState.CONNECTING -> pidAlive || hasVpnTransport
                else -> false
            }
        return if (isLive) recorded else VpnTunnelState.DISCONNECTED
    }

    private fun isProcessAlive(pid: Int): Boolean = File("/proc/$pid").exists()

    private fun hasActiveVpnTransport(): Boolean {
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return false

        @Suppress("DEPRECATION")
        val networks = cm.allNetworks
        return networks.any { network ->
            val caps = cm.getNetworkCapabilities(network)
            caps != null && caps.hasTransport(NetworkCapabilities.TRANSPORT_VPN)
        }
    }

    companion object {
        private const val TAG = "TsubasaTileService"
        private const val REQUEST_CODE_TILE_AUTH = 2001

        fun requestListeningState(context: Context) {
            try {
                TileService.requestListeningState(
                    context,
                    ComponentName(context, TsubasaTileService::class.java),
                )
            } catch (ex: SecurityException) {
                Timber.tag(TAG).w(ex, "failed to request Quick Settings tile refresh")
            } catch (ex: IllegalArgumentException) {
                Timber.tag(TAG).w(ex, "failed to resolve Quick Settings tile component")
            }
        }
    }
}
