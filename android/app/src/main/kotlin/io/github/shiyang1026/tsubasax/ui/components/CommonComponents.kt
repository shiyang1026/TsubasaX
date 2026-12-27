package io.github.shiyang1026.tsubasax.ui.components

import androidx.compose.foundation.background
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ColumnScope
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Bolt
import androidx.compose.material.icons.filled.CheckCircle
import androidx.compose.material.icons.filled.ErrorOutline
import androidx.compose.material.icons.filled.PowerSettingsNew
import androidx.compose.material.icons.filled.Speed
import androidx.compose.material.icons.filled.Sync
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material.icons.outlined.HourglassEmpty
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Card
import androidx.compose.material3.CardDefaults
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.LatencyClassifier
import io.github.shiyang1026.tsubasax.model.LatencyTier
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXRadius
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.theme.tsubasaColors
import io.github.shiyang1026.tsubasax.vpn.VpnLifecycleState

@Composable
fun outboundModeLabel(mode: String): String =
    when (mode) {
        TsubasaConstants.OUTBOUND_MODE_GLOBAL -> stringResource(R.string.outbound_mode_global_full)
        TsubasaConstants.OUTBOUND_MODE_DIRECT -> stringResource(R.string.outbound_mode_direct_full)
        else -> stringResource(R.string.outbound_mode_rule_full)
    }

@Composable
fun outboundModeShortLabel(mode: String): String =
    when (mode) {
        TsubasaConstants.OUTBOUND_MODE_GLOBAL -> stringResource(R.string.outbound_mode_global)
        TsubasaConstants.OUTBOUND_MODE_DIRECT -> stringResource(R.string.outbound_mode_direct)
        else -> stringResource(R.string.outbound_mode_rule)
    }

@Composable
fun vpnStateTitle(
    state: VpnLifecycleState,
    isTcpFallback: Boolean,
): String =
    when (state) {
        VpnLifecycleState.DISCONNECTED -> stringResource(R.string.vpn_state_disconnected)
        VpnLifecycleState.AUTHORIZING -> stringResource(R.string.vpn_state_authorizing)
        VpnLifecycleState.CONNECTING -> stringResource(R.string.vpn_state_connecting)
        VpnLifecycleState.CONNECTED ->
            stringResource(if (isTcpFallback) R.string.vpn_state_compatible else R.string.vpn_state_connected)
        VpnLifecycleState.DEGRADED ->
            stringResource(if (isTcpFallback) R.string.vpn_state_compatible else R.string.vpn_state_degraded)
        VpnLifecycleState.DISCONNECTING -> stringResource(R.string.vpn_state_disconnecting)
        VpnLifecycleState.RECOVERING -> stringResource(R.string.vpn_state_recovering)
    }

fun vpnStateIcon(
    state: VpnLifecycleState,
    isTcpFallback: Boolean,
): ImageVector =
    when (state) {
        VpnLifecycleState.DISCONNECTED -> Icons.Filled.PowerSettingsNew
        VpnLifecycleState.AUTHORIZING,
        VpnLifecycleState.CONNECTING,
        VpnLifecycleState.DISCONNECTING,
        VpnLifecycleState.RECOVERING,
        -> Icons.Filled.Sync

        VpnLifecycleState.CONNECTED ->
            if (isTcpFallback) Icons.Filled.Warning else Icons.Filled.CheckCircle

        VpnLifecycleState.DEGRADED -> Icons.Filled.Warning
    }

@Composable
fun vpnStateColor(
    state: VpnLifecycleState,
    isTcpFallback: Boolean,
): Color {
    val palette = MaterialTheme.tsubasaColors
    return when (state) {
        VpnLifecycleState.CONNECTED -> if (isTcpFallback) palette.warning else palette.connected
        VpnLifecycleState.DEGRADED -> palette.warning
        VpnLifecycleState.AUTHORIZING,
        VpnLifecycleState.CONNECTING,
        VpnLifecycleState.DISCONNECTING,
        VpnLifecycleState.RECOVERING,
        -> palette.brand

        VpnLifecycleState.DISCONNECTED -> MaterialTheme.colorScheme.onSurfaceVariant
    }
}

@Composable
fun StatusPill(
    label: String,
    icon: ImageVector,
    tint: Color,
    modifier: Modifier = Modifier,
) {
    val cdText = stringResource(R.string.status_pill_cd, label)
    Surface(
        modifier =
            modifier.semantics(mergeDescendants = true) {
                contentDescription = cdText
            },
        shape = RoundedCornerShape(TsubasaXRadius.Pill),
        color = tint.copy(alpha = 0.14f),
    ) {
        Row(
            modifier = Modifier.padding(horizontal = 10.dp, vertical = 4.dp),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(4.dp),
        ) {
            Icon(
                imageVector = icon,
                contentDescription = null,
                tint = tint,
                modifier = Modifier.size(14.dp),
            )
            Text(
                text = label,
                style = MaterialTheme.typography.labelMedium,
                color = tint,
                fontWeight = FontWeight.Medium,
            )
        }
    }
}

@Composable
fun LatencyBadge(
    delayMs: Int?,
    modifier: Modifier = Modifier,
) {
    val tier = LatencyClassifier.classify(delayMs)
    val palette = MaterialTheme.tsubasaColors
    val tint =
        when (tier) {
            LatencyTier.UNTESTED -> MaterialTheme.colorScheme.onSurfaceVariant
            else -> palette.latencyColor(tier)
        }
    val icon =
        when (tier) {
            LatencyTier.GOOD -> Icons.Filled.Bolt
            LatencyTier.MODERATE -> Icons.Filled.Speed
            LatencyTier.HIGH -> Icons.Filled.Warning
            LatencyTier.TIMEOUT -> Icons.Filled.ErrorOutline
            LatencyTier.UNTESTED -> Icons.Outlined.HourglassEmpty
        }
    val text =
        when (tier) {
            LatencyTier.UNTESTED -> stringResource(R.string.latency_untested)
            LatencyTier.TIMEOUT -> stringResource(R.string.latency_timeout)
            else -> "$delayMs ms"
        }
    val tierDesc =
        when (tier) {
            LatencyTier.GOOD -> stringResource(R.string.latency_tier_good)
            LatencyTier.MODERATE -> stringResource(R.string.latency_tier_moderate)
            LatencyTier.HIGH -> stringResource(R.string.latency_tier_high)
            LatencyTier.TIMEOUT -> stringResource(R.string.latency_tier_timeout)
            LatencyTier.UNTESTED -> stringResource(R.string.latency_tier_untested)
        }

    Row(
        modifier =
            modifier
                .background(tint.copy(alpha = 0.12f), RoundedCornerShape(TsubasaXRadius.Badge))
                .padding(horizontal = 8.dp, vertical = 3.dp)
                .semantics(mergeDescendants = true) {
                    contentDescription = "$tierDesc，$text"
                },
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = tint,
            modifier = Modifier.size(13.dp),
        )
        Spacer(modifier = Modifier.width(4.dp))
        Text(
            text = text,
            style = MaterialTheme.typography.labelSmall.tabularNumbers(),
            color = tint,
            fontWeight = FontWeight.Medium,
        )
    }
}

@Composable
fun SectionCard(
    modifier: Modifier = Modifier,
    title: String? = null,
    trailing: (@Composable () -> Unit)? = null,
    content: @Composable ColumnScope.() -> Unit,
) {
    Card(
        modifier = modifier.fillMaxWidth(),
        shape = RoundedCornerShape(TsubasaXRadius.Card),
        colors =
            CardDefaults.cardColors(
                containerColor = MaterialTheme.colorScheme.surfaceContainerLow,
            ),
    ) {
        Column(
            modifier = Modifier.padding(TsubasaXSpacing.Lg),
            verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
        ) {
            if (title != null || trailing != null) {
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    if (title != null) {
                        Text(
                            text = title,
                            style = MaterialTheme.typography.titleMedium,
                            fontWeight = FontWeight.SemiBold,
                        )
                    }
                    trailing?.invoke()
                }
            }
            content()
        }
    }
}

@Composable
fun EmptyStateCard(
    title: String,
    description: String,
    actionLabel: String? = null,
    onAction: (() -> Unit)? = null,
) {
    SectionCard {
        Text(
            text = title,
            style = MaterialTheme.typography.titleSmall,
            fontWeight = FontWeight.SemiBold,
        )
        Text(
            text = description,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (actionLabel != null && onAction != null) {
            Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
                TextButton(onClick = onAction) {
                    Text(actionLabel)
                }
            }
        }
    }
}

@Composable
fun ConfirmActionDialog(
    title: String,
    message: String,
    confirmText: String,
    isDestructive: Boolean = false,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit,
) {
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(title) },
        text = { Text(message) },
        confirmButton = {
            TextButton(onClick = onConfirm) {
                Text(
                    text = confirmText,
                    color =
                        if (isDestructive) {
                            MaterialTheme.colorScheme.error
                        } else {
                            MaterialTheme.colorScheme.primary
                        },
                )
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}
