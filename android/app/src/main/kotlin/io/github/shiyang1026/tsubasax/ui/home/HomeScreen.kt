package io.github.shiyang1026.tsubasax.ui.home

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.PowerSettingsNew
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.Button
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilledIconButton
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButtonDefaults
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.contentDescription
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.components.StatusPill
import io.github.shiyang1026.tsubasax.ui.components.TrafficSparklineChart
import io.github.shiyang1026.tsubasax.ui.components.outboundModeShortLabel
import io.github.shiyang1026.tsubasax.ui.components.vpnStateColor
import io.github.shiyang1026.tsubasax.ui.components.vpnStateIcon
import io.github.shiyang1026.tsubasax.ui.components.vpnStateTitle
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXRadius
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.theme.tsubasaColors
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState

@Composable
fun HomeScreen(
    uiState: MainUiState,
    onToggleConnection: () -> Unit,
    onSelectMode: (String) -> Unit,
    onQuickSelectDefaultOutbound: (String) -> Unit,
    onNavigateToNodes: () -> Unit,
    onRetryVpnPermission: () -> Unit,
    onDismissPermissionBanner: () -> Unit,
    onDismissRecoveryBanner: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val telemetry = remember(uiState.statusSnapshot) { uiState.statusSnapshot?.tsubasaTelemetry() }
    LazyColumn(
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Md),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        val hasBanners =
            uiState.recoveryBanner != null ||
                uiState.vpnPermissionDenied ||
                (!uiState.canStartTunnel && uiState.configLoaded)
        if (hasBanners) {
            item(key = "home_banners") {
                HomeAlertBanners(
                    uiState = uiState,
                    onNavigateToNodes = onNavigateToNodes,
                    onRetryVpnPermission = onRetryVpnPermission,
                    onDismissPermissionBanner = onDismissPermissionBanner,
                    onDismissRecoveryBanner = onDismissRecoveryBanner,
                )
            }
        }

        item(key = "connection_card") {
            ConnectionHeroCard(
                uiState = uiState,
                onToggleConnection = onToggleConnection,
                onSelectMode = onSelectMode,
                onQuickSelectDefaultOutbound = onQuickSelectDefaultOutbound,
                onNavigateToNodes = onNavigateToNodes,
            )
        }

        item(key = "traffic_activity_card") {
            RealtimeActivityCard(uiState = uiState)
        }

        if (telemetry != null && telemetry.outbounds.isNotEmpty()) {
            item(key = "tsubasa_telemetry") {
                TsubasaTelemetryCard(telemetry = telemetry)
            }
        }
    }
}

@Composable
private fun HomeAlertBanners(
    uiState: MainUiState,
    onNavigateToNodes: () -> Unit,
    onRetryVpnPermission: () -> Unit,
    onDismissPermissionBanner: () -> Unit,
    onDismissRecoveryBanner: () -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
        if (uiState.recoveryBanner != null) {
            AlertBannerCard(
                title = stringResource(R.string.home_recovery_title),
                message = uiState.recoveryBanner,
                primaryLabel = stringResource(R.string.home_ack),
                onPrimary = onDismissRecoveryBanner,
            )
        }
        if (uiState.vpnPermissionDenied) {
            AlertBannerCard(
                title = stringResource(R.string.home_vpn_denied_title),
                message = stringResource(R.string.home_vpn_denied_message),
                primaryLabel = stringResource(R.string.home_retry_authorize),
                onPrimary = onRetryVpnPermission,
                secondaryLabel = stringResource(R.string.home_ignore),
                onSecondary = onDismissPermissionBanner,
            )
        }
        if (!uiState.canStartTunnel && uiState.configLoaded) {
            AlertBannerCard(
                title = stringResource(R.string.home_empty_nodes_title),
                message = stringResource(R.string.home_empty_nodes_message),
                primaryLabel = stringResource(R.string.home_go_add_nodes),
                onPrimary = onNavigateToNodes,
            )
        }
    }
}

@Composable
private fun AlertBannerCard(
    title: String,
    message: String,
    primaryLabel: String,
    onPrimary: () -> Unit,
    secondaryLabel: String? = null,
    onSecondary: (() -> Unit)? = null,
) {
    SectionCard {
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            Icon(
                imageVector = Icons.Filled.Warning,
                contentDescription = null,
                tint = MaterialTheme.tsubasaColors.warning,
            )
            Text(
                text = title,
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
            )
        }
        Text(
            text = message,
            style = MaterialTheme.typography.bodyMedium,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.End,
        ) {
            if (secondaryLabel != null && onSecondary != null) {
                TextButton(onClick = onSecondary) {
                    Text(secondaryLabel)
                }
            }
            Button(onClick = onPrimary) {
                Text(primaryLabel)
            }
        }
    }
}

@Composable
private fun ConnectionHeroCard(
    uiState: MainUiState,
    onToggleConnection: () -> Unit,
    onSelectMode: (String) -> Unit,
    onQuickSelectDefaultOutbound: (String) -> Unit,
    onNavigateToNodes: () -> Unit,
) {
    SectionCard {
        ConnectionStatusHeader(uiState = uiState, onToggleConnection = onToggleConnection)
        OutboundQuickSelectorRow(
            uiState = uiState,
            onQuickSelect = onQuickSelectDefaultOutbound,
            onNavigateToNodes = onNavigateToNodes,
        )
        OutboundModeSegmentedRow(
            selectedMode = uiState.config.outboundMode,
            onSelectMode = onSelectMode,
        )
    }
}

@Composable
private fun ConnectionStatusHeader(
    uiState: MainUiState,
    onToggleConnection: () -> Unit,
) {
    val state = uiState.runtimeStatus.state
    val stateTint = vpnStateColor(state, uiState.isTcpFallback)
    val isConnected = uiState.runtimeStatus.isConnected

    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(
            modifier = Modifier.weight(1f),
            verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            StatusPill(
                label = vpnStateTitle(state, uiState.isTcpFallback),
                icon = vpnStateIcon(state, uiState.isTcpFallback),
                tint = stateTint,
            )
            Text(
                text = connectionSubtitleText(uiState, isConnected),
                style = MaterialTheme.typography.bodyMedium.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            uiState.runtimeStatus.lastError?.takeIf { it.isNotBlank() && !isConnected }?.let { err ->
                Text(text = err, style = MaterialTheme.typography.bodySmall, color = MaterialTheme.colorScheme.error)
            }
        }
        ConnectionPowerButton(
            isConnected = isConnected,
            enabled = !uiState.runtimeStatus.isTransitioning,
            stateTint = stateTint,
            onClick = onToggleConnection,
        )
    }
}

@Composable
private fun connectionSubtitleText(
    uiState: MainUiState,
    isConnected: Boolean,
): String {
    val duration = TrafficFormatter.formatDuration(uiState.sessionDurationSeconds)
    return when {
        uiState.isMeshOnlyMode && isConnected -> stringResource(R.string.home_mesh_only_connected, duration)
        uiState.isMeshOnlyMode -> stringResource(R.string.home_mesh_only_idle)
        isConnected -> stringResource(R.string.home_session_duration, duration)
        else -> stringResource(R.string.home_tap_to_connect)
    }
}

@Composable
private fun ConnectionPowerButton(
    isConnected: Boolean,
    enabled: Boolean,
    stateTint: androidx.compose.ui.graphics.Color,
    onClick: () -> Unit,
) {
    val powerContentDesc =
        stringResource(if (isConnected) R.string.home_cd_disconnect else R.string.home_cd_connect)
    FilledIconButton(
        onClick = onClick,
        enabled = enabled,
        shape = CircleShape,
        colors =
            IconButtonDefaults.filledIconButtonColors(
                containerColor = if (isConnected) stateTint else MaterialTheme.colorScheme.primary,
                contentColor = MaterialTheme.colorScheme.onPrimary,
            ),
        modifier = Modifier.size(64.dp).semantics { contentDescription = powerContentDesc },
    ) {
        Icon(
            imageVector = Icons.Filled.PowerSettingsNew,
            contentDescription = null,
            modifier = Modifier.size(30.dp),
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun OutboundModeSegmentedRow(
    selectedMode: String,
    onSelectMode: (String) -> Unit,
) {
    val modes =
        listOf(
            TsubasaConstants.OUTBOUND_MODE_RULE,
            TsubasaConstants.OUTBOUND_MODE_GLOBAL,
            TsubasaConstants.OUTBOUND_MODE_DIRECT,
        )
    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        modes.forEachIndexed { index, mode ->
            SegmentedButton(
                selected = selectedMode == mode,
                onClick = { onSelectMode(mode) },
                shape = SegmentedButtonDefaults.itemShape(index = index, count = modes.size),
            ) {
                Text(outboundModeShortLabel(mode))
            }
        }
    }
}

@Composable
private fun OutboundQuickSelectorRow(
    uiState: MainUiState,
    onQuickSelect: (String) -> Unit,
    onNavigateToNodes: () -> Unit,
) {
    var menuExpanded by remember { mutableStateOf(false) }
    val defaultGroup = uiState.groupsSnapshot.groups.firstOrNull { it.tag == TsubasaConstants.GROUP_DEFAULT }
    val candidateNames =
        defaultGroup?.all?.takeIf { it.isNotEmpty() }
            ?: uiState.config.allActiveNodes().map { it.name }
    val activeOutbound = resolveActiveOutboundLabel(uiState, defaultGroup?.now, candidateNames)
    val labelRes =
        if (uiState.isMeshOnlyMode) R.string.home_current_mode_label else R.string.home_current_outbound_label

    Box {
        Row(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = 52.dp)
                    .clip(RoundedCornerShape(TsubasaXRadius.Tile))
                    .background(MaterialTheme.colorScheme.surfaceContainerHigh)
                    .clickable {
                        if (candidateNames.isNotEmpty()) menuExpanded = true else onNavigateToNodes()
                    }.padding(horizontal = TsubasaXSpacing.Md, vertical = TsubasaXSpacing.Sm),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = stringResource(labelRes),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(activeOutbound, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.SemiBold)
            }
            Row(verticalAlignment = Alignment.CenterVertically, horizontalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = stringResource(R.string.action_switch),
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.primary,
                )
                Icon(
                    imageVector = Icons.Filled.ChevronRight,
                    contentDescription = stringResource(R.string.action_switch),
                    tint = MaterialTheme.colorScheme.primary,
                )
            }
        }
        DropdownMenu(expanded = menuExpanded, onDismissRequest = { menuExpanded = false }) {
            candidateNames.forEach { target ->
                DropdownMenuItem(
                    text = { Text(target) },
                    onClick = {
                        menuExpanded = false
                        onQuickSelect(target)
                    },
                )
            }
        }
    }
}

@Composable
private fun resolveActiveOutboundLabel(
    uiState: MainUiState,
    defaultGroupNow: String?,
    candidateNames: List<String>,
): String =
    if (uiState.isMeshOnlyMode) {
        stringResource(R.string.home_mesh_only_short)
    } else {
        uiState.statusSnapshot?.selectedDefault
            ?: defaultGroupNow
            ?: uiState.config.selectedMembers[TsubasaConstants.GROUP_DEFAULT]
            ?: candidateNames.firstOrNull()
            ?: stringResource(R.string.home_unselected)
    }

@Composable
private fun RealtimeActivityCard(uiState: MainUiState) {
    val palette = MaterialTheme.tsubasaColors
    val snapshot = uiState.statusSnapshot

    SectionCard(
        title = stringResource(R.string.home_realtime_activity),
        trailing = {
            Text(
                text = stringResource(R.string.home_active_connections, snapshot?.activeConnections ?: 0),
                style = MaterialTheme.typography.labelMedium.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        },
    ) {
        TrafficSparklineChart(samples = uiState.speedHistory)

        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
        ) {
            SpeedStatColumn(
                label = stringResource(R.string.home_download_speed),
                speedText = TrafficFormatter.formatSpeed(uiState.currentDownloadBps),
                totalText =
                    stringResource(
                        R.string.home_total_traffic,
                        TrafficFormatter.formatBytes(snapshot?.downloadTotal ?: 0L),
                    ),
                tint = palette.download,
                isDownload = true,
                modifier = Modifier.weight(1f),
            )
            SpeedStatColumn(
                label = stringResource(R.string.home_upload_speed),
                speedText = TrafficFormatter.formatSpeed(uiState.currentUploadBps),
                totalText =
                    stringResource(
                        R.string.home_total_traffic,
                        TrafficFormatter.formatBytes(snapshot?.uploadTotal ?: 0L),
                    ),
                tint = palette.upload,
                isDownload = false,
                modifier = Modifier.weight(1f),
            )
        }
    }
}

@Composable
private fun SpeedStatColumn(
    label: String,
    speedText: String,
    totalText: String,
    tint: androidx.compose.ui.graphics.Color,
    isDownload: Boolean,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier = modifier,
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Row(verticalAlignment = Alignment.CenterVertically) {
            Icon(
                imageVector = if (isDownload) Icons.Filled.ArrowDownward else Icons.Filled.ArrowUpward,
                contentDescription = null,
                tint = tint,
                modifier = Modifier.size(16.dp),
            )
            Spacer(modifier = Modifier.width(4.dp))
            Text(
                text = label,
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Text(
            text = speedText,
            style = MaterialTheme.typography.titleMedium.tabularNumbers(),
            fontWeight = FontWeight.SemiBold,
        )
        Text(
            text = totalText,
            style = MaterialTheme.typography.bodySmall.tabularNumbers(),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}
