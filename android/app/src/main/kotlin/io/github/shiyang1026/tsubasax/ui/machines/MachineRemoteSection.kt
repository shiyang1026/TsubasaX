package io.github.shiyang1026.tsubasax.ui.machines

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.DropdownMenu
import androidx.compose.material3.DropdownMenuItem
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.GroupInfo
import io.github.shiyang1026.tsubasax.model.MeshRemoteGroupSummary
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerObservation
import io.github.shiyang1026.tsubasax.model.MeshRemoteStatus
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.ui.components.outboundModeShortLabel
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.viewmodel.RemoteMachineSnapshot

private const val MAX_DISPLAYED_SERVER_USERS = 5

@Composable
internal fun MachineRemoteSection(
    snapshot: RemoteMachineSnapshot,
    onRefresh: () -> Unit,
    onSwitchOutbound: (group: String, target: String) -> Unit,
) {
    MachineRemoteHeader(
        isBusy = snapshot.isLoading || snapshot.isSwitching,
        onRefresh = onRefresh,
    )
    val hasPayload = snapshot.status != null || snapshot.serverObservation != null
    when {
        snapshot.remoteManageDisabled ->
            RemoteSectionNote(
                text = stringResource(R.string.mesh_remote_denied),
                isError = false,
            )

        !hasPayload && !snapshot.error.isNullOrBlank() ->
            RemoteSectionNote(text = snapshot.error, isError = true)

        !hasPayload && !snapshot.isLoading ->
            RemoteSectionNote(
                text = stringResource(R.string.mesh_remote_tap_to_load),
                isError = false,
            )

        snapshot.serverObservation != null ->
            MachineRemoteServerBody(
                observation = snapshot.serverObservation,
                error = snapshot.error,
            )

        snapshot.status != null ->
            MachineRemoteLoadedBody(
                status = snapshot.status,
                snapshot = snapshot,
                onSwitchOutbound = onSwitchOutbound,
            )
    }
}

@Composable
private fun MachineRemoteHeader(
    isBusy: Boolean,
    onRefresh: () -> Unit,
) {
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = stringResource(R.string.mesh_remote_section_title),
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (isBusy) {
            CircularProgressIndicator(strokeWidth = 2.dp, modifier = Modifier.padding(4.dp))
        } else {
            IconButton(onClick = onRefresh) {
                Icon(
                    imageVector = Icons.Filled.Refresh,
                    contentDescription = stringResource(R.string.mesh_remote_refresh),
                )
            }
        }
    }
}

@Composable
private fun MachineRemoteLoadedBody(
    status: MeshRemoteStatus,
    snapshot: RemoteMachineSnapshot,
    onSwitchOutbound: (group: String, target: String) -> Unit,
) {
    if (!snapshot.error.isNullOrBlank()) {
        RemoteSectionNote(text = snapshot.error, isError = true)
    }
    if (snapshot.isSwitching) {
        RemoteSectionNote(
            text = stringResource(R.string.mesh_remote_switching),
            isError = false,
        )
    }
    RemoteStatusSummaryRow(status = status, snapshot = snapshot)
    when {
        snapshot.groups.isNotEmpty() -> {
            snapshot.groups.forEach { group ->
                RemoteSwitchableGroupRow(
                    group = group,
                    isSwitching = snapshot.isSwitching,
                    onSelectTarget = { target -> onSwitchOutbound(group.tag, target) },
                )
            }
            RemoteSectionNote(
                text = stringResource(R.string.mesh_remote_rollback_note),
                isError = false,
            )
        }

        status.groups.isNotEmpty() -> {
            status.groups.forEach { summary ->
                RemoteReadOnlyGroupRow(summary = summary)
            }
        }

        else ->
            RemoteSectionNote(
                text = stringResource(R.string.mesh_remote_no_groups),
                isError = false,
            )
    }
}

@Composable
private fun RemoteStatusSummaryRow(
    status: MeshRemoteStatus,
    snapshot: RemoteMachineSnapshot,
) {
    val activeConns = snapshot.connections?.totalCount ?: status.activeConnections
    val upTotal = snapshot.connections?.uploadTotal ?: status.uploadTotal
    val downTotal = snapshot.connections?.downloadTotal ?: status.downloadTotal
    val stateLabel =
        if (status.running) {
            stringResource(R.string.mesh_remote_running)
        } else {
            stringResource(R.string.mesh_remote_stopped)
        }
    val versionSuffix =
        status.version
            .trim()
            .takeIf { it.isNotEmpty() }
            ?.let { " · $it" }
            .orEmpty()
    val metaParts =
        buildList {
            status.mode.trim().takeIf { it.isNotEmpty() }?.let { mode ->
                add(stringResource(R.string.mesh_remote_mode_label, outboundModeShortLabel(mode)))
            }
            status.selectedDefault.trim().takeIf { it.isNotEmpty() }?.let { selected ->
                add(stringResource(R.string.mesh_remote_default_outbound, selected))
            }
        }
    ListItem(
        headlineContent = {
            Text(
                text = "${stringResource(R.string.mesh_remote_status_title)} · $stateLabel$versionSuffix",
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        supportingContent = {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text =
                        stringResource(
                            R.string.mesh_remote_connections_summary,
                            activeConns,
                            TrafficFormatter.formatBytes(upTotal),
                            TrafficFormatter.formatBytes(downTotal),
                        ),
                    style = MaterialTheme.typography.bodySmall.tabularNumbers(),
                )
                if (metaParts.isNotEmpty()) {
                    Text(
                        text = metaParts.joinToString(" · "),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                        maxLines = 1,
                        overflow = TextOverflow.Ellipsis,
                    )
                }
            }
        },
    )
}

@Composable
private fun MachineRemoteServerBody(
    observation: MeshRemoteServerObservation,
    error: String?,
) {
    if (!error.isNullOrBlank()) {
        RemoteSectionNote(text = error, isError = true)
    }
    ListItem(
        headlineContent = {
            Text(
                text = stringResource(R.string.mesh_remote_server_title),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        supportingContent = {
            Text(
                text =
                    stringResource(
                        R.string.mesh_remote_server_summary,
                        observation.userCount,
                        observation.activeFlowCount,
                        TrafficFormatter.formatBytes(observation.totalBytesFromClient),
                        TrafficFormatter.formatBytes(observation.totalBytesToClient),
                    ),
                style = MaterialTheme.typography.bodySmall.tabularNumbers(),
            )
        },
    )
    observation.users.take(MAX_DISPLAYED_SERVER_USERS).forEach { user ->
        ListItem(
            headlineContent = {
                Text(
                    text = user.name.ifBlank { "-" },
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            },
            supportingContent = {
                Text(
                    text =
                        stringResource(
                            R.string.mesh_remote_server_user_meta,
                            user.sessions,
                            user.flows,
                            TrafficFormatter.formatBytes(user.bytesFromClient),
                            TrafficFormatter.formatBytes(user.bytesToClient),
                        ),
                    style = MaterialTheme.typography.bodySmall.tabularNumbers(),
                )
            },
        )
    }
    RemoteSectionNote(
        text = stringResource(R.string.mesh_remote_server_readonly_note),
        isError = false,
    )
}

@Composable
private fun RemoteSwitchableGroupRow(
    group: GroupInfo,
    isSwitching: Boolean,
    onSelectTarget: (String) -> Unit,
) {
    var expanded by remember { mutableStateOf(false) }
    val canSwitch = group.all.size > 1
    ListItem(
        headlineContent = {
            Text(text = group.tag, maxLines = 1, overflow = TextOverflow.Ellipsis)
        },
        supportingContent = {
            Text(
                text = group.now.ifBlank { "-" },
                style = MaterialTheme.typography.bodySmall,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        trailingContent = {
            if (canSwitch) {
                Box {
                    TextButton(enabled = !isSwitching, onClick = { expanded = true }) {
                        Text(stringResource(R.string.action_switch))
                    }
                    DropdownMenu(expanded = expanded, onDismissRequest = { expanded = false }) {
                        group.all.forEach { candidate ->
                            DropdownMenuItem(
                                text = { Text(candidate) },
                                onClick = {
                                    expanded = false
                                    if (candidate != group.now) {
                                        onSelectTarget(candidate)
                                    }
                                },
                            )
                        }
                    }
                }
            }
        },
    )
}

@Composable
private fun RemoteReadOnlyGroupRow(summary: MeshRemoteGroupSummary) {
    ListItem(
        headlineContent = {
            Text(text = summary.tag, maxLines = 1, overflow = TextOverflow.Ellipsis)
        },
        supportingContent = {
            Text(
                text = summary.now.ifBlank { "-" },
                style = MaterialTheme.typography.bodySmall,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
    )
}

@Composable
private fun RemoteSectionNote(
    text: String,
    isError: Boolean,
) {
    Text(
        text = text,
        style = MaterialTheme.typography.bodySmall,
        color = if (isError) MaterialTheme.colorScheme.error else MaterialTheme.colorScheme.onSurfaceVariant,
        modifier = Modifier.padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Xs),
    )
}
