package io.github.shiyang1026.tsubasax.ui.machines

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.navigationBarsPadding
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ContentCopy
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.AppMeshExitInput
import io.github.shiyang1026.tsubasax.model.MeshDiagnostics
import io.github.shiyang1026.tsubasax.model.MeshPeerLink
import io.github.shiyang1026.tsubasax.model.MeshPeerNode
import io.github.shiyang1026.tsubasax.model.MeshPeerStatus
import io.github.shiyang1026.tsubasax.model.MeshServiceThing
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.viewmodel.RemoteMachineSnapshot
import kotlin.math.roundToInt

data class SelectedMeshMachine(
    val networkId: String,
    val isShare: Boolean,
    val isSelf: Boolean,
    val node: MeshPeerNode,
    val linkFromSelf: MeshPeerLink?,
    val relayPeers: List<MeshPeerNode> = emptyList(),
    val inNetwork: Boolean = true,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun MachineDetailSheet(
    selected: SelectedMeshMachine,
    configuredExits: List<AppMeshExitInput>,
    things: List<MeshServiceThing>?,
    isLoadingThings: Boolean,
    thingsError: String?,
    remoteSnapshot: RemoteMachineSnapshot,
    onDismiss: () -> Unit,
    onLoadThings: () -> Unit,
    onRefreshRemote: () -> Unit,
    onSwitchRemoteOutbound: (group: String, target: String) -> Unit,
    onAddAsExit: () -> Unit,
    onRequestShare: (initialTarget: String?) -> Unit,
    onRequestEdit: () -> Unit,
    onRequestRevokeOrLeave: () -> Unit,
    onShowMessage: (String) -> Unit,
) {
    val context = LocalContext.current
    val node = selected.node
    val fqdn = node.internalFqdn()
    val alreadyDirectExit =
        configuredExits.any { it.exitNode == node.name && it.viaNode.isNullOrBlank() }
    val alreadyExit = alreadyDirectExit && selected.relayPeers.isEmpty()

    LaunchedEffect(node.id, selected.networkId) {
        if (!selected.isSelf) {
            onLoadThings()
        }
    }

    ModalBottomSheet(onDismissRequest = onDismiss) {
        MachineDetailSheetBody(
            selected = selected,
            fqdn = fqdn,
            alreadyExit = alreadyExit,
            things = things,
            isLoadingThings = isLoadingThings,
            thingsError = thingsError,
            remoteSnapshot = remoteSnapshot,
            onCopyText = { label, value ->
                copyTextToClipboard(context, label, value)
                onShowMessage(context.getString(R.string.copied_value_msg, value))
            },
            onLoadThings = onLoadThings,
            onRefreshRemote = onRefreshRemote,
            onSwitchRemoteOutbound = onSwitchRemoteOutbound,
            onAddAsExit = onAddAsExit,
            onRequestShare = onRequestShare,
            onRequestEdit = onRequestEdit,
            onRequestRevokeOrLeave = onRequestRevokeOrLeave,
        )
    }
}

@Composable
private fun MachineDetailSheetBody(
    selected: SelectedMeshMachine,
    fqdn: String,
    alreadyExit: Boolean,
    things: List<MeshServiceThing>?,
    isLoadingThings: Boolean,
    thingsError: String?,
    remoteSnapshot: RemoteMachineSnapshot,
    onCopyText: (label: String, value: String) -> Unit,
    onLoadThings: () -> Unit,
    onRefreshRemote: () -> Unit,
    onSwitchRemoteOutbound: (group: String, target: String) -> Unit,
    onAddAsExit: () -> Unit,
    onRequestShare: (initialTarget: String?) -> Unit,
    onRequestEdit: () -> Unit,
    onRequestRevokeOrLeave: () -> Unit,
) {
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .verticalScroll(rememberScrollState())
                .navigationBarsPadding()
                .padding(bottom = TsubasaXSpacing.Xl),
    ) {
        val deviceAddrLabel = stringResource(R.string.mesh_detail_device_addr_label)
        val insideIpLabel = stringResource(R.string.mesh_detail_inside_ip_label)
        val serviceAddrLabel = stringResource(R.string.mesh_detail_service_addr_label)
        val displayTitle =
            MeshDiagnostics.resolveNodeDisplayTitle(selected.node) { fp ->
                stringResource(R.string.mesh_peer_pending_name, fp)
            }
        MachineSheetHeader(
            displayTitle = displayTitle,
            canCopyDomain = selected.node.name.isNotBlank(),
            insideIp = selected.node.inside,
            onCopyAddress = { onCopyText(deviceAddrLabel, fqdn) },
        )
        HorizontalDivider()
        MachineSheetMetadata(
            selected = selected,
            onCopyInsideIp = { ip -> onCopyText(insideIpLabel, ip) },
        )
        MachineDetailPeerSections(
            selected = selected,
            fqdn = fqdn,
            things = things,
            isLoadingThings = isLoadingThings,
            thingsError = thingsError,
            remoteSnapshot = remoteSnapshot,
            onLoadThings = onLoadThings,
            onRefreshRemote = onRefreshRemote,
            onSwitchRemoteOutbound = onSwitchRemoteOutbound,
            onCopyService = { address -> onCopyText(serviceAddrLabel, address) },
            onRequestShare = onRequestShare,
        )
        HorizontalDivider()
        MachineSheetActions(
            selected = selected,
            alreadyExit = alreadyExit,
            onAddAsExit = onAddAsExit,
            onRequestShare = { onRequestShare(null) },
            onRequestEdit = onRequestEdit,
            onRequestRevokeOrLeave = onRequestRevokeOrLeave,
        )
    }
}

@Composable
private fun MachineDetailPeerSections(
    selected: SelectedMeshMachine,
    fqdn: String,
    things: List<MeshServiceThing>?,
    isLoadingThings: Boolean,
    thingsError: String?,
    remoteSnapshot: RemoteMachineSnapshot,
    onLoadThings: () -> Unit,
    onRefreshRemote: () -> Unit,
    onSwitchRemoteOutbound: (group: String, target: String) -> Unit,
    onCopyService: (String) -> Unit,
    onRequestShare: (initialTarget: String?) -> Unit,
) {
    val node = selected.node
    if (!selected.isSelf) {
        HorizontalDivider()
        MachineServicesSection(
            nodeName = node.name,
            fqdn = fqdn,
            canShare = !selected.isShare,
            things = things,
            isLoading = isLoadingThings,
            error = thingsError,
            onRefresh = onLoadThings,
            onCopyService = onCopyService,
            onShareService = { port -> onRequestShare("${node.name}:$port") },
        )
    }
    if (!selected.isSelf && !selected.isShare && !node.guest) {
        HorizontalDivider()
        MachineRemoteSection(
            snapshot = remoteSnapshot,
            onRefresh = onRefreshRemote,
            onSwitchOutbound = onSwitchRemoteOutbound,
        )
    }
}

@Composable
private fun MachineSheetHeader(
    displayTitle: String,
    canCopyDomain: Boolean,
    insideIp: String,
    onCopyAddress: () -> Unit,
) {
    ListItem(
        headlineContent = {
            Text(
                text = displayTitle,
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        supportingContent = {
            Text(
                text = insideIp.ifBlank { stringResource(R.string.mesh_detail_no_inside_ip) },
                style = MaterialTheme.typography.bodySmall.tabularNumbers(),
            )
        },
        trailingContent = {
            if (canCopyDomain) {
                IconButton(onClick = onCopyAddress) {
                    Icon(
                        Icons.Filled.ContentCopy,
                        contentDescription = stringResource(R.string.mesh_detail_cd_copy_addr),
                    )
                }
            }
        },
    )
}

@Composable
private fun MachineSheetMetadata(
    selected: SelectedMeshMachine,
    onCopyInsideIp: (String) -> Unit,
) {
    val node = selected.node
    val link = selected.linkFromSelf
    val relayBy = link?.by?.takeIf { it.isNotBlank() }
    val status =
        MeshDiagnostics.resolvePeerStatus(
            node = node,
            isSelf = selected.isSelf,
            inNetwork = selected.inNetwork,
            link = link,
        )
    val connectionText =
        when (status) {
            MeshPeerStatus.SELF -> stringResource(R.string.mesh_detail_current_device)
            MeshPeerStatus.AWAITING_HANDSHAKE -> stringResource(R.string.mesh_peer_awaiting_handshake)
            MeshPeerStatus.OFFLINE -> stringResource(R.string.mesh_detail_no_session)
            MeshPeerStatus.ONLINE_RELAY ->
                if (relayBy != null) {
                    stringResource(R.string.mesh_detail_path_via, relayBy, link!!.rttMs.roundToInt())
                } else {
                    stringResource(R.string.mesh_detail_path_relay, link!!.rttMs.roundToInt())
                }
            MeshPeerStatus.ONLINE_DIRECT ->
                stringResource(R.string.mesh_detail_path_direct, link!!.rttMs.roundToInt())
        }
    if (node.inside.isNotBlank()) {
        ListItem(
            headlineContent = { Text(stringResource(R.string.mesh_detail_inside_ip_label)) },
            supportingContent = { Text(node.inside, style = MaterialTheme.typography.bodySmall.tabularNumbers()) },
            trailingContent = {
                IconButton(onClick = { onCopyInsideIp(node.inside) }) {
                    Icon(
                        Icons.Filled.ContentCopy,
                        contentDescription = stringResource(R.string.mesh_detail_cd_copy_ip),
                    )
                }
            },
        )
    }
    ListItem(
        headlineContent = { Text(stringResource(R.string.mesh_detail_connection_path)) },
        supportingContent = { Text(connectionText, style = MaterialTheme.typography.bodySmall.tabularNumbers()) },
    )
    if (node.behind.isNotEmpty()) {
        ListItem(
            headlineContent = { Text(stringResource(R.string.mesh_detail_subnets)) },
            supportingContent = { Text(node.behind.joinToString(", ")) },
        )
    }
}

@Composable
private fun MachineServicesSection(
    nodeName: String,
    fqdn: String,
    canShare: Boolean,
    things: List<MeshServiceThing>?,
    isLoading: Boolean,
    error: String?,
    onRefresh: () -> Unit,
    onCopyService: (String) -> Unit,
    onShareService: (Int) -> Unit,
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
            text = stringResource(R.string.mesh_remote_services_title),
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (isLoading) {
            CircularProgressIndicator(strokeWidth = 2.dp, modifier = Modifier.padding(4.dp))
        } else {
            IconButton(onClick = onRefresh) {
                Icon(
                    Icons.Filled.Refresh,
                    contentDescription = stringResource(R.string.mesh_detail_cd_refresh_services),
                )
            }
        }
    }
    if (!error.isNullOrBlank()) {
        Text(
            text = error,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.error,
            modifier = Modifier.padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Xs),
        )
    } else if (things.isNullOrEmpty() && !isLoading) {
        Text(
            text = stringResource(R.string.mesh_detail_no_services),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            modifier = Modifier.padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Sm),
        )
    } else {
        things.orEmpty().forEach { thing ->
            MachineServiceRow(
                nodeName = nodeName,
                fqdn = fqdn,
                canShare = canShare,
                thing = thing,
                onCopyService = onCopyService,
                onShareService = onShareService,
            )
        }
    }
}

@Composable
private fun MachineServiceRow(
    nodeName: String,
    fqdn: String,
    canShare: Boolean,
    thing: MeshServiceThing,
    onCopyService: (String) -> Unit,
    onShareService: (Int) -> Unit,
) {
    val label =
        thing.title
            .ifBlank { thing.program }
            .ifBlank { thing.speaks.ifBlank { stringResource(R.string.mesh_detail_port_fallback, thing.port) } }
    val address = "$fqdn:${thing.port}"
    ListItem(
        headlineContent = { Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        supportingContent = {
            val proto =
                thing.speaks
                    .takeIf { it.isNotBlank() }
                    ?.let { " · $it" }
                    .orEmpty()
            Text(":${thing.port}$proto", style = MaterialTheme.typography.bodySmall.tabularNumbers())
        },
        trailingContent = {
            Row {
                IconButton(onClick = { onCopyService(address) }) {
                    Icon(
                        Icons.Filled.ContentCopy,
                        contentDescription = stringResource(R.string.mesh_detail_cd_copy_service, nodeName),
                    )
                }
                if (canShare) {
                    IconButton(onClick = { onShareService(thing.port) }) {
                        Icon(
                            Icons.Filled.Share,
                            contentDescription = stringResource(R.string.mesh_detail_cd_share_port, thing.port),
                        )
                    }
                }
            }
        },
    )
}

@Composable
private fun MachineSheetActions(
    selected: SelectedMeshMachine,
    alreadyExit: Boolean,
    onAddAsExit: () -> Unit,
    onRequestShare: () -> Unit,
    onRequestEdit: () -> Unit,
    onRequestRevokeOrLeave: () -> Unit,
) {
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Md),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
    ) {
        if (!selected.isSelf && selected.node.isExitEligible()) {
            Button(
                onClick = onAddAsExit,
                enabled = !alreadyExit,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    stringResource(
                        if (alreadyExit) R.string.mesh_detail_exit_added else R.string.mesh_detail_add_exit,
                    ),
                )
            }
            if (alreadyExit) {
                Text(
                    text = stringResource(R.string.mesh_detail_exit_switch_hint),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        if (!selected.isShare && !selected.node.guest) {
            OutlinedButton(
                onClick = onRequestShare,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(stringResource(R.string.mesh_detail_create_temp_share))
            }
            OutlinedButton(
                onClick = onRequestEdit,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(stringResource(R.string.mesh_detail_edit_node))
            }
        }
        val destructiveLabel =
            when {
                selected.isShare -> stringResource(R.string.mesh_detail_remove_share)
                selected.isSelf -> stringResource(R.string.mesh_leave_primary)
                else -> stringResource(R.string.mesh_detail_revoke_device)
            }
        TextButton(
            onClick = onRequestRevokeOrLeave,
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(destructiveLabel, color = MaterialTheme.colorScheme.error)
        }
    }
}
