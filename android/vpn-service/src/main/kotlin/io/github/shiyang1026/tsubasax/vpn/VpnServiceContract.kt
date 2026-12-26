package io.github.shiyang1026.tsubasax.vpn

import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import io.github.shiyang1026.tsubasax.model.TsubasaConstants

object VpnServiceContract {
    const val ACTION_START = "io.github.shiyang1026.tsubasax.vpn.ACTION_START"
    const val ACTION_STOP = "io.github.shiyang1026.tsubasax.vpn.ACTION_STOP"
    const val ACTION_BIND_CONTROL = "io.github.shiyang1026.tsubasax.vpn.ACTION_BIND_CONTROL"
    const val ACTION_VPN_AUTHORIZE_AND_START = "io.github.shiyang1026.tsubasax.action.VPN_AUTHORIZE_AND_START"

    const val EXTRA_CONFIG_FILE_PATH = "extra_config_file_path"
    const val EXTRA_ACTIVE_NODE_NAME = "extra_active_node_name"
    const val EXTRA_OUTBOUND_MODE = "extra_outbound_mode"
    const val EXTRA_ALLOW_LAN = "extra_allow_lan"
}

enum class VpnTunnelState(
    val code: Int,
) {
    DISCONNECTED(0),
    CONNECTING(1),
    CONNECTED(2),
    DISCONNECTING(3),
    ERROR(4),
    ;

    val isActiveOrTransitioning: Boolean
        get() = this == CONNECTING || this == CONNECTED

    companion object {
        fun fromCode(code: Int): VpnTunnelState = entries.firstOrNull { it.code == code } ?: DISCONNECTED
    }
}

data class VpnServiceSnapshot(
    val state: VpnTunnelState = VpnTunnelState.DISCONNECTED,
    val activeNodeName: String = "",
    val outboundMode: String = TsubasaConstants.OUTBOUND_MODE_RULE,
    val connectedSinceEpochMs: Long = 0L,
    val uploadSpeedBps: Long = 0L,
    val downloadSpeedBps: Long = 0L,
    val statusSnapshot: StatusSnapshot? = null,
    val lastError: String? = null,
    val serviceBound: Boolean = false,
)

class VpnStateMachine(
    private val clockEpochMs: () -> Long = System::currentTimeMillis,
) {
    private val lock = Any()
    private var current = VpnServiceSnapshot()

    fun snapshot(): VpnServiceSnapshot = synchronized(lock) { current }

    fun beginConnecting(
        activeNodeName: String,
        outboundMode: String,
    ): VpnServiceSnapshot =
        synchronized(lock) {
            current =
                current.copy(
                    state = VpnTunnelState.CONNECTING,
                    activeNodeName = activeNodeName,
                    outboundMode = outboundMode.ifBlank { TsubasaConstants.OUTBOUND_MODE_RULE },
                    connectedSinceEpochMs = 0L,
                    uploadSpeedBps = 0L,
                    downloadSpeedBps = 0L,
                    statusSnapshot = null,
                    lastError = null,
                )
            current
        }

    fun markConnected(): VpnServiceSnapshot =
        synchronized(lock) {
            check(current.state == VpnTunnelState.CONNECTING || current.state == VpnTunnelState.CONNECTED) {
                "Cannot transition to CONNECTED from ${current.state}"
            }
            val since =
                if (current.connectedSinceEpochMs > 0L) {
                    current.connectedSinceEpochMs
                } else {
                    clockEpochMs()
                }
            current =
                current.copy(
                    state = VpnTunnelState.CONNECTED,
                    connectedSinceEpochMs = since,
                    lastError = null,
                )
            current
        }

    fun beginDisconnecting(): VpnServiceSnapshot =
        synchronized(lock) {
            if (current.state == VpnTunnelState.DISCONNECTED) {
                return@synchronized current
            }
            current =
                current.copy(
                    state = VpnTunnelState.DISCONNECTING,
                    uploadSpeedBps = 0L,
                    downloadSpeedBps = 0L,
                )
            current
        }

    fun markDisconnected(errorMessage: String? = null): VpnServiceSnapshot =
        synchronized(lock) {
            val nextState =
                if (errorMessage.isNullOrBlank()) {
                    VpnTunnelState.DISCONNECTED
                } else {
                    VpnTunnelState.ERROR
                }
            current =
                current.copy(
                    state = nextState,
                    connectedSinceEpochMs = 0L,
                    uploadSpeedBps = 0L,
                    downloadSpeedBps = 0L,
                    statusSnapshot = null,
                    lastError = errorMessage?.ifBlank { null },
                )
            current
        }

    fun updateOutboundMode(mode: String): VpnServiceSnapshot =
        synchronized(lock) {
            val trimmed = mode.trim()
            if (trimmed.isNotEmpty()) {
                current = current.copy(outboundMode = trimmed)
            }
            current
        }

    fun updateActiveNode(nodeName: String): VpnServiceSnapshot =
        synchronized(lock) {
            val trimmed = nodeName.trim()
            if (trimmed.isNotEmpty()) {
                current = current.copy(activeNodeName = trimmed)
            }
            current
        }

    fun updateTelemetry(
        statusSnapshot: StatusSnapshot?,
        uploadSpeedBps: Long,
        downloadSpeedBps: Long,
    ): VpnServiceSnapshot =
        synchronized(lock) {
            if (current.state != VpnTunnelState.CONNECTED) {
                return@synchronized current
            }
            val resolvedMode = statusSnapshot?.mode?.ifBlank { null } ?: current.outboundMode
            val resolvedNode = statusSnapshot?.selectedDefault?.ifBlank { null } ?: current.activeNodeName
            current =
                current.copy(
                    activeNodeName = resolvedNode,
                    outboundMode = resolvedMode,
                    uploadSpeedBps = uploadSpeedBps.coerceAtLeast(0L),
                    downloadSpeedBps = downloadSpeedBps.coerceAtLeast(0L),
                    statusSnapshot = statusSnapshot,
                )
            current
        }
}
