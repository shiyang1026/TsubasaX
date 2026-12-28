package io.github.shiyang1026.tsubasax.ui.nodes

import androidx.compose.runtime.Composable
import androidx.compose.ui.res.stringResource
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import java.util.Locale

internal sealed interface NodeLookDisplay {
    data object QuicAuto : NodeLookDisplay

    data class QuicWithSni(
        val sni: String,
    ) : NodeLookDisplay

    data object TlsAuto : NodeLookDisplay

    data class TlsWithSni(
        val sni: String,
    ) : NodeLookDisplay

    data class Custom(
        val look: String,
        val sni: String?,
    ) : NodeLookDisplay
}

internal fun resolveNodeLookDisplay(
    look: String?,
    sni: String?,
): NodeLookDisplay? {
    val cleanLook = look?.trim()?.lowercase(Locale.ROOT).orEmpty()
    if (cleanLook.isEmpty()) return null
    val cleanSni = sni?.trim().orEmpty()
    return when (cleanLook) {
        "quic" -> if (cleanSni.isEmpty()) NodeLookDisplay.QuicAuto else NodeLookDisplay.QuicWithSni(cleanSni)
        "tls" -> if (cleanSni.isEmpty()) NodeLookDisplay.TlsAuto else NodeLookDisplay.TlsWithSni(cleanSni)
        else -> NodeLookDisplay.Custom(cleanLook, cleanSni.ifEmpty { null })
    }
}

internal fun formatManualNodeSubtitle(
    node: AppNodeInput,
    lookSummary: String?,
): String {
    val base = "${node.server} · ${(node.transport ?: "udp").uppercase(Locale.ROOT)}"
    return if (lookSummary.isNullOrBlank()) base else "$base · $lookSummary"
}

@Composable
internal fun formatNodeLookSummary(
    look: String?,
    sni: String?,
): String? =
    when (val display = resolveNodeLookDisplay(look = look, sni = sni)) {
        null -> null
        NodeLookDisplay.QuicAuto -> stringResource(R.string.nodes_look_quic_auto)
        is NodeLookDisplay.QuicWithSni -> stringResource(R.string.nodes_look_quic_sni, display.sni)
        NodeLookDisplay.TlsAuto -> stringResource(R.string.nodes_look_tls_auto)
        is NodeLookDisplay.TlsWithSni -> stringResource(R.string.nodes_look_tls_sni, display.sni)
        is NodeLookDisplay.Custom ->
            if (display.sni == null) {
                "look=${display.look}"
            } else {
                "look=${display.look} (${display.sni})"
            }
    }
