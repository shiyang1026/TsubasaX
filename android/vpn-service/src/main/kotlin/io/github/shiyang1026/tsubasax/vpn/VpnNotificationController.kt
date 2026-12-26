package io.github.shiyang1026.tsubasax.vpn

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import androidx.core.app.NotificationCompat
import androidx.core.app.ServiceCompat
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.model.TsubasaConstants

data class NotificationUpdate(
    val state: VpnTunnelState,
    val activeNodeName: String = "",
    val outboundMode: String = TsubasaConstants.OUTBOUND_MODE_RULE,
    val uploadSpeedBps: Long = 0L,
    val downloadSpeedBps: Long = 0L,
    val uploadTotalBytes: Long = 0L,
    val downloadTotalBytes: Long = 0L,
)

class NotificationThrottlePolicy(
    private val minStatsIntervalMs: Long = TsubasaConstants.NOTIFICATION_THROTTLE_MS,
    private val elapsedRealtimeMs: () -> Long = SystemClock::elapsedRealtime,
    private val isScreenInteractive: () -> Boolean = { true },
) {
    private val lock = Any()
    private var lastState: VpnTunnelState? = null
    private var lastActiveNode: String? = null
    private var lastOutboundMode: String? = null
    private var lastStatsEmitMs: Long = Long.MIN_VALUE
    private var lastStatsSignature: String? = null

    fun shouldEmit(update: NotificationUpdate): Boolean =
        synchronized(lock) {
            val now = elapsedRealtimeMs()
            val statsSignature = formatStatsSignature(update)
            val stateChanged =
                lastState != update.state ||
                    lastActiveNode != update.activeNodeName ||
                    lastOutboundMode != update.outboundMode

            if (stateChanged) {
                lastState = update.state
                lastActiveNode = update.activeNodeName
                lastOutboundMode = update.outboundMode
                lastStatsEmitMs = now
                lastStatsSignature = statsSignature
                return@synchronized true
            }

            if (!isScreenInteractive()) {
                return@synchronized false
            }

            if (lastStatsEmitMs != Long.MIN_VALUE && now - lastStatsEmitMs < minStatsIntervalMs) {
                return@synchronized false
            }

            if (statsSignature == lastStatsSignature) {
                return@synchronized false
            }

            lastStatsEmitMs = now
            lastStatsSignature = statsSignature
            true
        }

    fun reset() {
        synchronized(lock) {
            lastState = null
            lastActiveNode = null
            lastOutboundMode = null
            lastStatsEmitMs = Long.MIN_VALUE
            lastStatsSignature = null
        }
    }

    private fun formatStatsSignature(update: NotificationUpdate): String =
        "${update.uploadSpeedBps}|${update.downloadSpeedBps}|${update.uploadTotalBytes}|${update.downloadTotalBytes}"
}

class VpnNotificationController(
    private val context: Context,
    private val throttlePolicy: NotificationThrottlePolicy = defaultThrottlePolicy(context),
) {
    private val notificationManager: NotificationManager =
        context.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager

    fun ensureChannel() {
        val channel =
            NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.tsubasa_vpn_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = context.getString(R.string.tsubasa_vpn_channel_description)
                setShowBadge(false)
                enableVibration(false)
                setSound(null, null)
            }
        notificationManager.createNotificationChannel(channel)
    }

    fun startForeground(
        service: Service,
        update: NotificationUpdate,
    ) {
        ensureChannel()
        throttlePolicy.reset()
        throttlePolicy.shouldEmit(update)
        val notification = buildNotification(update)
        val foregroundType =
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
                ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE
            } else {
                0
            }
        ServiceCompat.startForeground(service, NOTIFICATION_ID, notification, foregroundType)
    }

    fun updateIfNeeded(update: NotificationUpdate): Boolean {
        if (!throttlePolicy.shouldEmit(update)) {
            return false
        }
        ensureChannel()
        notificationManager.notify(NOTIFICATION_ID, buildNotification(update))
        return true
    }

    fun stopForegroundAndClear(service: Service) {
        throttlePolicy.reset()
        ServiceCompat.stopForeground(service, ServiceCompat.STOP_FOREGROUND_REMOVE)
        notificationManager.cancel(NOTIFICATION_ID)
    }

    private fun buildNotification(update: NotificationUpdate): Notification {
        val title = buildTitle(update)
        val content = buildContent(update)
        val builder =
            NotificationCompat
                .Builder(context, CHANNEL_ID)
                .setSmallIcon(R.drawable.ic_tsubasa_tile)
                .setContentTitle(title)
                .setContentText(content)
                .setOngoing(update.state != VpnTunnelState.DISCONNECTED && update.state != VpnTunnelState.ERROR)
                .setOnlyAlertOnce(true)
                .setSilent(true)
                .setCategory(NotificationCompat.CATEGORY_SERVICE)
                .setPriority(NotificationCompat.PRIORITY_LOW)
                .setVisibility(NotificationCompat.VISIBILITY_PUBLIC)

        buildLaunchPendingIntent()?.let { builder.setContentIntent(it) }
        if (update.state == VpnTunnelState.CONNECTING || update.state == VpnTunnelState.CONNECTED) {
            builder.addAction(
                0,
                context.getString(R.string.tsubasa_vpn_notification_action_disconnect),
                buildDisconnectPendingIntent(),
            )
        }
        return builder.build()
    }

    private fun buildTitle(update: NotificationUpdate): String {
        val statusText =
            when (update.state) {
                VpnTunnelState.CONNECTING -> context.getString(R.string.tsubasa_vpn_notification_connecting)
                VpnTunnelState.CONNECTED -> context.getString(R.string.tsubasa_vpn_notification_connected)
                VpnTunnelState.DISCONNECTING -> context.getString(R.string.tsubasa_vpn_notification_disconnecting)
                VpnTunnelState.ERROR -> context.getString(R.string.tsubasa_vpn_notification_error)
                VpnTunnelState.DISCONNECTED -> context.getString(R.string.tsubasa_tile_state_disconnected)
            }
        val node = update.activeNodeName.trim()
        return if (node.isNotEmpty() && update.state == VpnTunnelState.CONNECTED) {
            "TsubasaX · $node"
        } else {
            "TsubasaX · $statusText"
        }
    }

    private fun buildContent(update: NotificationUpdate): String {
        if (update.state != VpnTunnelState.CONNECTED) {
            return update.activeNodeName.trim().ifEmpty { context.getString(R.string.tsubasa_tile_label) }
        }
        val downSpeed = TrafficFormatter.formatSpeed(update.downloadSpeedBps)
        val upSpeed = TrafficFormatter.formatSpeed(update.uploadSpeedBps)
        val totalTraffic = TrafficFormatter.formatBytes(update.uploadTotalBytes + update.downloadTotalBytes)
        return "↓ $downSpeed  ↑ $upSpeed  · $totalTraffic"
    }

    private fun buildLaunchPendingIntent(): PendingIntent? {
        val launchIntent = context.packageManager.getLaunchIntentForPackage(context.packageName) ?: return null
        launchIntent.addFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP)
        return PendingIntent.getActivity(
            context,
            REQUEST_CODE_OPEN_APP,
            launchIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    private fun buildDisconnectPendingIntent(): PendingIntent {
        val stopIntent =
            Intent(context, TsubasaVpnService::class.java).apply {
                action = VpnServiceContract.ACTION_STOP
            }
        return PendingIntent.getService(
            context,
            REQUEST_CODE_DISCONNECT,
            stopIntent,
            PendingIntent.FLAG_IMMUTABLE or PendingIntent.FLAG_UPDATE_CURRENT,
        )
    }

    companion object {
        const val CHANNEL_ID = "tsubasax_vpn_status"
        const val NOTIFICATION_ID = 1026
        private const val REQUEST_CODE_OPEN_APP = 1001
        private const val REQUEST_CODE_DISCONNECT = 1002

        fun defaultThrottlePolicy(context: Context): NotificationThrottlePolicy {
            val powerManager = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
            return NotificationThrottlePolicy(
                minStatsIntervalMs = TsubasaConstants.NOTIFICATION_THROTTLE_MS,
                elapsedRealtimeMs = SystemClock::elapsedRealtime,
                isScreenInteractive = { powerManager?.isInteractive != false },
            )
        }
    }
}
