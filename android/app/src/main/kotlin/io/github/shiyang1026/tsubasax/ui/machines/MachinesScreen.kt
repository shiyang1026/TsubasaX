package io.github.shiyang1026.tsubasax.ui.machines

import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.height
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.CircleShape
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.Button
import androidx.compose.material3.FilledTonalButton
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.AppMeshExitInput
import io.github.shiyang1026.tsubasax.model.MeshDiagnostics
import io.github.shiyang1026.tsubasax.model.MeshInvitation
import io.github.shiyang1026.tsubasax.model.MeshNetworkView
import io.github.shiyang1026.tsubasax.model.MeshPeerLink
import io.github.shiyang1026.tsubasax.model.MeshPeerNode
import io.github.shiyang1026.tsubasax.model.MeshPeerStatus
import io.github.shiyang1026.tsubasax.model.MeshStatusResponse
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.components.ConfirmActionDialog
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.theme.tsubasaColors
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.MeshActions
import io.github.shiyang1026.tsubasax.ui.viewmodel.RemoteMachineSnapshot
import io.github.shiyang1026.tsubasax.vpn.VpnLifecycleState
import kotlin.math.roundToInt

private data class MachinesModalState(
    val showCreate: Boolean = false,
    val showJoin: Boolean = false,
    val inviteInitialRole: String? = null,
    val selectedMachine: SelectedMeshMachine? = null,
    val addExitTarget: Pair<MeshPeerNode, List<MeshPeerNode>>? = null,
    val shareTarget: Pair<MeshPeerNode, String?>? = null,
    val editTarget: MeshPeerNode? = null,
    val revokeTarget: Pair<String, String>? = null,
    val leaveTarget: Pair<String, String>? = null,
    val modalError: MeshModalError? = null,
)

@Composable
fun MachinesScreen(
    uiState: MainUiState,
    actions: MeshActions,
    onEnableMeshAndConnect: () -> Unit,
    onVisibilityChanged: (Boolean) -> Unit,
    onShowMessage: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    DisposableEffect(Unit) {
        onVisibilityChanged(true)
        onDispose { onVisibilityChanged(false) }
    }

    var modals by remember { mutableStateOf(MachinesModalState()) }

    MachinesScreenContent(
        uiState = uiState,
        actions = actions,
        onEnableMeshAndConnect = onEnableMeshAndConnect,
        onUpdateModals = { modals = it },
        currentModals = { modals },
        modifier = modifier,
    )
    MachinesModalHost(
        uiState = uiState,
        actions = actions,
        modals = modals,
        onUpdateModals = { modals = it },
        onShowMessage = onShowMessage,
    )
}

@Composable
private fun MachinesScreenContent(
    uiState: MainUiState,
    actions: MeshActions,
    onEnableMeshAndConnect: () -> Unit,
    currentModals: () -> MachinesModalState,
    onUpdateModals: (MachinesModalState) -> Unit,
    modifier: Modifier = Modifier,
) {
    val status = uiState.meshStatus
    val isJoined = status != null && (status.primary != null || status.shares.isNotEmpty())
    val isReloadingWithSnapshot =
        uiState.runtimeStatus.state == VpnLifecycleState.CONNECTING && status != null
    val isConnectedOrReloading = uiState.runtimeStatus.isConnected || isReloadingWithSnapshot
    Column(modifier = modifier.fillMaxSize()) {
        if (uiState.isMeshLoading || uiState.isMeshMutating || isReloadingWithSnapshot) {
            LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
        }
        when {
            !isConnectedOrReloading ->
                MachinesDisconnectedView(
                    meshEnabled = uiState.config.mesh.enabled,
                    enableDht = uiState.config.mesh.enableDht,
                    exits = uiState.config.mesh.exits,
                    onEnableAndConnect = onEnableMeshAndConnect,
                    onToggleDht = actions::setEnableDht,
                    onToggleExit = actions::toggleMeshExit,
                    onRemoveExit = actions::removeMeshExit,
                )

            status == null || !isJoined ->
                MachinesUnjoinedView(
                    meshError = uiState.meshError,
                    enableDht = uiState.config.mesh.enableDht,
                    onCreateNetwork = {
                        onUpdateModals(currentModals().copy(showCreate = true, modalError = null))
                    },
                    onJoinOrReceiveShare = {
                        onUpdateModals(currentModals().copy(showJoin = true, modalError = null))
                    },
                    onToggleDht = actions::setEnableDht,
                )

            else ->
                MachinesJoinedList(
                    status = status,
                    enableDht = uiState.config.mesh.enableDht,
                    exits = uiState.config.mesh.exits,
                    onRefresh = { actions.refreshStatus(silent = false) },
                    onInvite = { onUpdateModals(currentModals().copy(inviteInitialRole = "own", modalError = null)) },
                    onInviteServer = {
                        onUpdateModals(currentModals().copy(inviteInitialRole = "server", modalError = null))
                    },
                    onJoin = { onUpdateModals(currentModals().copy(showJoin = true, modalError = null)) },
                    onSelectMachine = {
                        onUpdateModals(currentModals().copy(selectedMachine = it, modalError = null))
                    },
                    onRevokeInvitation = { inv ->
                        onUpdateModals(
                            currentModals().copy(revokeTarget = inv.id to inv.id, modalError = null),
                        )
                    },
                    onLeaveNetwork = { netId, label ->
                        onUpdateModals(
                            currentModals().copy(leaveTarget = netId to label, modalError = null),
                        )
                    },
                    onToggleExit = actions::toggleMeshExit,
                    onRemoveExit = actions::removeMeshExit,
                    onToggleDht = actions::setEnableDht,
                )
        }
    }
}

@Composable
private fun MachinesDisconnectedView(
    meshEnabled: Boolean,
    enableDht: Boolean,
    exits: List<AppMeshExitInput>,
    onEnableAndConnect: () -> Unit,
    onToggleDht: (Boolean) -> Unit,
    onToggleExit: (String, Boolean) -> Unit,
    onRemoveExit: (String) -> Unit,
) {
    LazyColumn(modifier = Modifier.fillMaxSize()) {
        item(key = "disconnected_prompt") {
            Column(
                modifier = Modifier.fillMaxWidth().padding(horizontal = TsubasaXSpacing.Xl, vertical = 32.dp),
                verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
            ) {
                Text(
                    text =
                        stringResource(
                            if (meshEnabled) {
                                R.string.mesh_disconnected_enabled_title
                            } else {
                                R.string.mesh_disconnected_disabled_title
                            },
                        ),
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    text = stringResource(R.string.mesh_disconnected_desc),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Button(onClick = onEnableAndConnect) {
                    Text(
                        stringResource(
                            if (meshEnabled) R.string.mesh_start_connect else R.string.mesh_enable_and_connect,
                        ),
                    )
                }
            }
            HorizontalDivider()
        }
        meshExitItems(exits = exits, keyPrefix = "offline_exit", onToggle = onToggleExit, onRemove = onRemoveExit)
        item(key = "offline_dht") {
            MeshDhtOptionRow(enabled = enableDht, onToggle = onToggleDht)
        }
    }
}

@Composable
private fun MachinesUnjoinedView(
    meshError: String?,
    enableDht: Boolean,
    onCreateNetwork: () -> Unit,
    onJoinOrReceiveShare: () -> Unit,
    onToggleDht: (Boolean) -> Unit,
) {
    Column(modifier = Modifier.fillMaxSize().verticalScroll(rememberScrollState())) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = TsubasaXSpacing.Xl, vertical = 28.dp),
            verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
        ) {
            Text(
                text = stringResource(R.string.mesh_unjoined_title),
                style = MaterialTheme.typography.titleLarge,
                fontWeight = FontWeight.SemiBold,
            )
            MeshOnboardingStepsCard()
            if (!meshError.isNullOrBlank()) {
                Text(
                    text = meshError,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.error,
                )
            }
            Spacer(modifier = Modifier.height(TsubasaXSpacing.Xs))
            Button(onClick = onCreateNetwork, modifier = Modifier.fillMaxWidth()) {
                Text(stringResource(R.string.mesh_create_network_primary))
            }
            OutlinedButton(onClick = onJoinOrReceiveShare, modifier = Modifier.fillMaxWidth()) {
                Text(stringResource(R.string.mesh_join_existing_network))
            }
        }
        HorizontalDivider()
        MeshDhtOptionRow(enabled = enableDht, onToggle = onToggleDht)
    }
}

@Composable
private fun MachinesJoinedList(
    status: MeshStatusResponse,
    enableDht: Boolean,
    exits: List<AppMeshExitInput>,
    onRefresh: () -> Unit,
    onInvite: () -> Unit,
    onInviteServer: () -> Unit,
    onJoin: () -> Unit,
    onSelectMachine: (SelectedMeshMachine) -> Unit,
    onRevokeInvitation: (MeshInvitation) -> Unit,
    onLeaveNetwork: (id: String, label: String) -> Unit,
    onToggleExit: (String, Boolean) -> Unit,
    onRemoveExit: (String) -> Unit,
    onToggleDht: (Boolean) -> Unit,
) {
    val primary = status.primary
    val diagnostic =
        remember(status, enableDht) {
            MeshDiagnostics.resolveConnectivityDiagnostic(status = status, enableDht = enableDht)
        }
    LazyColumn(modifier = Modifier.fillMaxSize()) {
        item(key = "status_strip") {
            MeshTopStatusStrip(status = status, onInvite = onInvite, onJoin = onJoin, onRefresh = onRefresh)
            HorizontalDivider()
        }
        item(key = "diagnostic_banner") {
            MeshDiagnosticBanner(
                diagnostic = diagnostic,
                onEnableDht = { onToggleDht(true) },
                onAddServerNode = onInviteServer,
            )
        }
        if (primary != null) {
            primaryPeerItems(primary = primary, onSelectMachine = onSelectMachine)
        }
        if (status.shares.isNotEmpty()) {
            sharePeerItems(shares = status.shares, onSelectMachine = onSelectMachine)
        }
        val invitations = primary?.invitations.orEmpty()
        if (invitations.isNotEmpty()) {
            invitationItems(invitations = invitations, onRevoke = onRevokeInvitation)
        }
        meshExitItems(exits = exits, keyPrefix = "exit", onToggle = onToggleExit, onRemove = onRemoveExit)
        item(key = "mesh_options") {
            MachinesSectionHeader(stringResource(R.string.mesh_options_header))
            MeshDhtOptionRow(enabled = enableDht, onToggle = onToggleDht)
            HorizontalDivider()
            if (primary != null) {
                val currentNetLabel = stringResource(R.string.mesh_current_network_label)
                TextButton(
                    onClick = { onLeaveNetwork(TsubasaConstants.MESH_PRIMARY_NETWORK_ID, currentNetLabel) },
                    modifier = Modifier.fillMaxWidth().padding(vertical = TsubasaXSpacing.Sm),
                ) {
                    Text(stringResource(R.string.mesh_leave_primary), color = MaterialTheme.colorScheme.error)
                }
            }
        }
    }
}

private fun LazyListScope.primaryPeerItems(
    primary: MeshNetworkView,
    onSelectMachine: (SelectedMeshMachine) -> Unit,
) {
    val activeNodes = primary.activeNodes()
    item(key = "primary_header") {
        MachinesSectionHeader(stringResource(R.string.mesh_my_devices, activeNodes.size))
    }
    items(activeNodes, key = { "primary_${it.id}" }) { node ->
        val isSelf = node.id == primary.self
        val link = if (isSelf) null else primary.linkFromSelfTo(node.id)
        MachinePeerRow(
            node = node,
            isSelf = isSelf,
            isShare = false,
            inNetwork = primary.joined,
            link = link,
            onClick = {
                onSelectMachine(
                    SelectedMeshMachine(
                        networkId = primary.id.ifBlank { TsubasaConstants.MESH_PRIMARY_NETWORK_ID },
                        isShare = false,
                        isSelf = isSelf,
                        node = node,
                        linkFromSelf = link,
                        relayPeers = primary.eligibleRelayPeers(node),
                        inNetwork = primary.joined,
                    ),
                )
            },
        )
        HorizontalDivider()
    }
}

private fun LazyListScope.sharePeerItems(
    shares: List<MeshNetworkView>,
    onSelectMachine: (SelectedMeshMachine) -> Unit,
) {
    item(key = "shares_header") {
        MachinesSectionHeader(stringResource(R.string.mesh_received_shares))
    }
    shares.forEach { shareNet ->
        val remoteNodes = shareNet.activeNodes().filter { it.id != shareNet.self }
        items(remoteNodes, key = { "share_${shareNet.id}_${it.id}" }) { node ->
            val link = shareNet.linkFromSelfTo(node.id)
            MachinePeerRow(
                node = node,
                isSelf = false,
                isShare = true,
                inNetwork = shareNet.joined,
                link = link,
                onClick = {
                    onSelectMachine(
                        SelectedMeshMachine(
                            networkId = shareNet.id,
                            isShare = true,
                            isSelf = false,
                            node = node,
                            linkFromSelf = link,
                            inNetwork = shareNet.joined,
                        ),
                    )
                },
            )
            HorizontalDivider()
        }
    }
}

private fun LazyListScope.invitationItems(
    invitations: List<MeshInvitation>,
    onRevoke: (MeshInvitation) -> Unit,
) {
    item(key = "invites_header") {
        MachinesSectionHeader(stringResource(R.string.mesh_pending_invitations))
    }
    items(invitations, key = { "inv_${it.id}" }) { inv ->
        val validUntil = inv.until.take(16).replace('T', ' ')
        ListItem(
            headlineContent = {
                Text(
                    stringResource(
                        if (inv.guest) R.string.mesh_invite_temp_share else R.string.mesh_invite_device,
                    ),
                )
            },
            supportingContent = {
                Text(
                    text = stringResource(R.string.mesh_invite_valid_until, validUntil),
                    style = MaterialTheme.typography.bodySmall.tabularNumbers(),
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            },
            trailingContent = {
                TextButton(onClick = { onRevoke(inv) }) {
                    Text(stringResource(R.string.mesh_action_revoke), color = MaterialTheme.colorScheme.error)
                }
            },
        )
        HorizontalDivider()
    }
}

private fun LazyListScope.meshExitItems(
    exits: List<AppMeshExitInput>,
    keyPrefix: String,
    onToggle: (String, Boolean) -> Unit,
    onRemove: (String) -> Unit,
) {
    if (exits.isEmpty()) return
    item(key = "${keyPrefix}_header") {
        MachinesSectionHeader(stringResource(R.string.mesh_configured_exits))
    }
    items(exits, key = { "${keyPrefix}_${it.tag}" }) { exit ->
        MeshExitRow(exit = exit, onToggle = onToggle, onRemove = onRemove)
        HorizontalDivider()
    }
}

@Composable
private fun MeshTopStatusStrip(
    status: MeshStatusResponse,
    onInvite: () -> Unit,
    onJoin: () -> Unit,
    onRefresh: () -> Unit,
) {
    val primary = status.primary
    val totalCount =
        (primary?.activeNodes()?.size ?: 0) +
            status.shares.sumOf { share -> share.activeNodes().count { it.id != share.self } }
    val headline =
        primary?.selfName?.takeIf { it.isNotBlank() }?.let { "$it.internal" }
            ?: stringResource(R.string.mesh_guest_mode)

    Row(
        modifier = Modifier.fillMaxWidth().padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Md),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Row(
            modifier = Modifier.weight(1f),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            Box(
                modifier =
                    Modifier
                        .size(10.dp)
                        .clip(CircleShape)
                        .background(MaterialTheme.tsubasaColors.connected),
            )
            Column {
                Text(
                    text = headline,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = stringResource(R.string.mesh_total_devices, totalCount),
                    style = MaterialTheme.typography.bodySmall.tabularNumbers(),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        Row(
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs),
        ) {
            if (primary != null) {
                FilledTonalButton(onClick = onInvite) {
                    Text(stringResource(R.string.mesh_action_add_device), maxLines = 1)
                }
            }
            TextButton(onClick = onJoin) {
                Text(stringResource(R.string.mesh_action_receive_share), maxLines = 1)
            }
            IconButton(onClick = onRefresh) {
                Icon(Icons.Filled.Refresh, contentDescription = stringResource(R.string.mesh_cd_refresh_devices))
            }
        }
    }
}

@Composable
private fun MachinePeerRow(
    node: MeshPeerNode,
    isSelf: Boolean,
    isShare: Boolean,
    inNetwork: Boolean,
    link: MeshPeerLink?,
    onClick: () -> Unit,
) {
    val peerStatus =
        MeshDiagnostics.resolvePeerStatus(
            node = node,
            isSelf = isSelf,
            inNetwork = inNetwork,
            link = link,
        )
    val dotColor =
        when (peerStatus) {
            MeshPeerStatus.SELF,
            MeshPeerStatus.ONLINE_DIRECT,
            MeshPeerStatus.ONLINE_RELAY,
            -> MaterialTheme.tsubasaColors.connected
            MeshPeerStatus.AWAITING_HANDSHAKE -> MaterialTheme.tsubasaColors.warning
            MeshPeerStatus.OFFLINE -> MaterialTheme.colorScheme.outlineVariant
        }

    val peerLabels =
        PeerRowLabels(
            selfLabel = stringResource(R.string.mesh_peer_self),
            offlineLabel = stringResource(R.string.mesh_peer_offline),
            awaitingHandshakeLabel = stringResource(R.string.mesh_peer_awaiting_handshake),
            directLabel = stringResource(R.string.mesh_peer_direct),
            relayLabel = stringResource(R.string.mesh_peer_relay),
            guestShareLabel = stringResource(R.string.mesh_peer_guest_share),
            exitEligibleLabel = stringResource(R.string.mesh_peer_exit_eligible),
            defaultRoleLabel = stringResource(R.string.mesh_peer_default_role),
        )
    val relayBy = link?.by?.takeIf { it.isNotBlank() }
    val trailingText =
        if (peerStatus == MeshPeerStatus.ONLINE_RELAY && relayBy != null) {
            stringResource(R.string.mesh_peer_via_relay, link!!.rttMs.roundToInt(), relayBy)
        } else {
            formatPeerLinkTrailing(
                isSelf = isSelf,
                link = link,
                labels = peerLabels,
                node = node,
                inNetwork = inNetwork,
            )
        }
    val headlineText =
        MeshDiagnostics.resolveNodeDisplayTitle(node) { fp ->
            stringResource(R.string.mesh_peer_pending_name, fp)
        }

    ListItem(
        modifier = Modifier.clickable(onClick = onClick),
        leadingContent = {
            Box(modifier = Modifier.size(10.dp).clip(CircleShape).background(dotColor))
        },
        headlineContent = {
            Text(text = headlineText, maxLines = 1, overflow = TextOverflow.Ellipsis)
        },
        supportingContent = {
            Text(
                text = formatPeerSupportingLine(node = node, isSelf = isSelf, isShare = isShare, labels = peerLabels),
                style = MaterialTheme.typography.bodySmall.tabularNumbers(),
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        trailingContent = {
            Text(
                text = trailingText,
                style = MaterialTheme.typography.labelMedium.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
            )
        },
    )
}

@Composable
private fun MeshExitRow(
    exit: AppMeshExitInput,
    onToggle: (String, Boolean) -> Unit,
    onRemove: (String) -> Unit,
) {
    val via = exit.viaNode?.trim()?.takeIf { it.isNotEmpty() }
    val routeText =
        if (via != null) {
            stringResource(R.string.mesh_exit_via_route, via, exit.exitNode)
        } else {
            stringResource(R.string.mesh_exit_direct_route, exit.exitNode)
        }
    ListItem(
        headlineContent = { Text(exit.tag, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        supportingContent = { Text(routeText, maxLines = 1, overflow = TextOverflow.Ellipsis) },
        trailingContent = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Switch(
                    checked = exit.isEffectivelyEnabled(),
                    onCheckedChange = { checked -> onToggle(exit.tag, checked) },
                )
                IconButton(onClick = { onRemove(exit.tag) }) {
                    Icon(
                        Icons.Filled.Delete,
                        contentDescription = stringResource(R.string.mesh_cd_remove_exit, exit.tag),
                    )
                }
            }
        },
    )
}

@Composable
private fun MeshDhtOptionRow(
    enabled: Boolean,
    onToggle: (Boolean) -> Unit,
) {
    ListItem(
        headlineContent = { Text(stringResource(R.string.mesh_dht_title)) },
        supportingContent = { Text(stringResource(R.string.mesh_dht_subtitle)) },
        trailingContent = { Switch(checked = enabled, onCheckedChange = onToggle) },
    )
}

@Composable
private fun MachinesSectionHeader(title: String) {
    Text(
        text = title,
        style = MaterialTheme.typography.labelLarge,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
        modifier =
            Modifier.padding(
                start = TsubasaXSpacing.Lg,
                end = TsubasaXSpacing.Lg,
                top = TsubasaXSpacing.Md,
                bottom = TsubasaXSpacing.Xs,
            ),
    )
}

@Composable
private fun MachinesModalHost(
    uiState: MainUiState,
    actions: MeshActions,
    modals: MachinesModalState,
    onUpdateModals: (MachinesModalState) -> Unit,
    onShowMessage: (String) -> Unit,
) {
    if (modals.showCreate) {
        CreateNetworkDialog(
            isSubmitting = uiState.isMeshMutating,
            error = modals.modalError,
            onDismiss = { onUpdateModals(modals.copy(showCreate = false, modalError = null)) },
            onCreate = { name ->
                onUpdateModals(modals.copy(modalError = null))
                actions.createNetwork(deviceName = name) { result ->
                    result
                        .onSuccess { onUpdateModals(modals.copy(showCreate = false, modalError = null)) }
                        .onFailure { err ->
                            onUpdateModals(modals.copy(modalError = MeshModalError.fromThrowable(err)))
                        }
                }
            },
        )
    }
    if (modals.showJoin) {
        JoinMeshDialog(
            isSubmitting = uiState.isMeshMutating,
            error = modals.modalError,
            onDismiss = { onUpdateModals(modals.copy(showJoin = false, modalError = null)) },
            onJoin = { line, name ->
                onUpdateModals(modals.copy(modalError = null))
                actions.joinNetwork(line = line, deviceName = name) { result ->
                    result
                        .onSuccess { onUpdateModals(modals.copy(showJoin = false, modalError = null)) }
                        .onFailure { err ->
                            onUpdateModals(modals.copy(modalError = MeshModalError.fromThrowable(err)))
                        }
                }
            },
            onShowMessage = onShowMessage,
        )
    }
    modals.inviteInitialRole?.let { initialRole ->
        InviteDeviceDialog(
            initialRole = initialRole,
            canManage = uiState.meshStatus?.primary?.effectiveCanManage() == true,
            isSubmitting = uiState.isMeshMutating,
            error = modals.modalError,
            onDismiss = { onUpdateModals(modals.copy(inviteInitialRole = null, modalError = null)) },
            onInvite = { role, key ->
                onUpdateModals(modals.copy(modalError = null))
                actions.inviteDevice(role = role, ownerKey = key) { result ->
                    result
                        .onSuccess { onUpdateModals(modals.copy(inviteInitialRole = null, modalError = null)) }
                        .onFailure { err ->
                            onUpdateModals(modals.copy(modalError = MeshModalError.fromThrowable(err)))
                        }
                }
            },
        )
    }
    MachinesSelectedSheetDialog(
        uiState = uiState,
        actions = actions,
        modals = modals,
        onUpdateModals = onUpdateModals,
        onShowMessage = onShowMessage,
    )
    MachinesNodeActionDialogs(
        uiState = uiState,
        actions = actions,
        modals = modals,
        onUpdateModals = onUpdateModals,
    )
    MachinesConfirmAndRevealDialogs(
        uiState = uiState,
        actions = actions,
        modals = modals,
        onUpdateModals = onUpdateModals,
        onShowMessage = onShowMessage,
    )
}

@Composable
private fun MachinesSelectedSheetDialog(
    uiState: MainUiState,
    actions: MeshActions,
    modals: MachinesModalState,
    onUpdateModals: (MachinesModalState) -> Unit,
    onShowMessage: (String) -> Unit,
) {
    val baseSelected = modals.selectedMachine ?: return
    val selected =
        remember(baseSelected, uiState.meshStatus) {
            resolveLiveSelectedMachine(baseSelected, uiState.meshStatus)
        }
    val selectedUnavailable =
        remember(baseSelected, uiState.meshStatus, selected) {
            isSelectedMachineUnavailable(baseSelected, uiState.meshStatus) || selected.node.isRevoked()
        }
    LaunchedEffect(selectedUnavailable) {
        if (selectedUnavailable) {
            onUpdateModals(modals.copy(selectedMachine = null, modalError = null))
        }
    }
    if (selectedUnavailable) return
    val remoteSnapshot =
        uiState.remoteMachinesByName[selected.node.name] ?: RemoteMachineSnapshot()
    val tempShareLabel = stringResource(R.string.mesh_invite_temp_share)
    val currentNetLabel = stringResource(R.string.mesh_current_network_label)
    MachineDetailSheet(
        selected = selected,
        configuredExits = uiState.config.mesh.exits,
        things = uiState.nodeThingsByName[selected.node.name],
        isLoadingThings = uiState.loadingThingsNode == selected.node.name,
        thingsError = uiState.nodeThingsError,
        remoteSnapshot = remoteSnapshot,
        onDismiss = { onUpdateModals(modals.copy(selectedMachine = null, modalError = null)) },
        onLoadThings = { actions.loadNodeThings(selected.node.name, selected.networkId) },
        onRefreshRemote = {
            actions.remote.loadRemoteSnapshot(selected.node.name, selected.networkId)
        },
        onSwitchRemoteOutbound = { group, target ->
            actions.remote.switchRemoteOutbound(
                nodeName = selected.node.name,
                group = group,
                targetOutbound = target,
                networkId = selected.networkId,
            )
        },
        onAddAsExit = {
            if (selected.relayPeers.isEmpty()) {
                actions.addMeshExit(selected.node.name)
            } else {
                onUpdateModals(
                    modals.copy(
                        selectedMachine = null,
                        addExitTarget = selected.node to selected.relayPeers,
                        modalError = null,
                    ),
                )
            }
        },
        onRequestShare = { initial ->
            onUpdateModals(
                modals.copy(selectedMachine = null, shareTarget = selected.node to initial, modalError = null),
            )
        },
        onRequestEdit = {
            onUpdateModals(modals.copy(selectedMachine = null, editTarget = selected.node, modalError = null))
        },
        onRequestRevokeOrLeave = {
            onUpdateModals(
                resolveDestructiveModalState(modals, selected, tempShareLabel, currentNetLabel)
                    .copy(modalError = null),
            )
        },
        onShowMessage = onShowMessage,
    )
}

private fun resolveDestructiveModalState(
    modals: MachinesModalState,
    selected: SelectedMeshMachine,
    tempShareLabel: String,
    currentNetLabel: String,
): MachinesModalState =
    when {
        selected.isShare ->
            modals.copy(selectedMachine = null, leaveTarget = selected.networkId to tempShareLabel)
        selected.isSelf ->
            modals.copy(
                selectedMachine = null,
                leaveTarget = TsubasaConstants.MESH_PRIMARY_NETWORK_ID to currentNetLabel,
            )
        else ->
            modals.copy(
                selectedMachine = null,
                revokeTarget = selected.node.id to selected.node.name.ifBlank { selected.node.id },
            )
    }

@Composable
private fun MachinesNodeActionDialogs(
    uiState: MainUiState,
    actions: MeshActions,
    modals: MachinesModalState,
    onUpdateModals: (MachinesModalState) -> Unit,
) {
    modals.addExitTarget?.let { (exitNode, relayPeers) ->
        AddMeshExitDialog(
            exitNode = exitNode,
            relayPeers = relayPeers,
            onDismiss = { onUpdateModals(modals.copy(addExitTarget = null)) },
            onConfirm = { viaNode ->
                onUpdateModals(modals.copy(addExitTarget = null))
                actions.addMeshExit(exitNode = exitNode.name, viaNode = viaNode)
            },
        )
    }
    modals.shareTarget?.let { (node, initialTarget) ->
        ShareNodeDialog(
            node = node,
            discoveredThings = uiState.nodeThingsByName[node.name].orEmpty(),
            initialTarget = initialTarget,
            isSubmitting = uiState.isMeshMutating,
            error = modals.modalError,
            onDismiss = { onUpdateModals(modals.copy(shareTarget = null, modalError = null)) },
            onConfirm = { targets, title, key ->
                onUpdateModals(modals.copy(modalError = null))
                actions.shareNodeTargets(targets = targets, title = title, ownerKey = key) { result ->
                    result
                        .onSuccess { onUpdateModals(modals.copy(shareTarget = null, modalError = null)) }
                        .onFailure { err ->
                            onUpdateModals(modals.copy(modalError = MeshModalError.fromThrowable(err)))
                        }
                }
            },
        )
    }
    modals.editTarget?.let { node ->
        EditMeshNodeDialog(
            node = node,
            isSubmitting = uiState.isMeshMutating,
            error = modals.modalError,
            onDismiss = { onUpdateModals(modals.copy(editTarget = null, modalError = null)) },
            onSave = { name, role, behind, key ->
                onUpdateModals(modals.copy(modalError = null))
                actions.changeNode(
                    who = node.id,
                    name = name,
                    can = role,
                    behindCidrs = behind,
                    ownerKey = key,
                ) { result ->
                    result
                        .onSuccess { onUpdateModals(modals.copy(editTarget = null, modalError = null)) }
                        .onFailure { err ->
                            onUpdateModals(modals.copy(modalError = MeshModalError.fromThrowable(err)))
                        }
                }
            },
        )
    }
}

@Composable
private fun MachinesConfirmAndRevealDialogs(
    uiState: MainUiState,
    actions: MeshActions,
    modals: MachinesModalState,
    onUpdateModals: (MachinesModalState) -> Unit,
    onShowMessage: (String) -> Unit,
) {
    modals.revokeTarget?.let { (who, label) ->
        RevokeMeshNodeDialog(
            targetLabel = label,
            isSubmitting = uiState.isMeshMutating,
            error = modals.modalError,
            onDismiss = { onUpdateModals(modals.copy(revokeTarget = null, modalError = null)) },
            onConfirm = { ownerKey ->
                onUpdateModals(modals.copy(modalError = null))
                actions.revokeTarget(who = who, ownerKey = ownerKey) { result ->
                    result
                        .onSuccess { onUpdateModals(modals.copy(revokeTarget = null, modalError = null)) }
                        .onFailure { err ->
                            onUpdateModals(modals.copy(modalError = MeshModalError.fromThrowable(err)))
                        }
                }
            },
        )
    }
    modals.leaveTarget?.let { (id, label) ->
        ConfirmActionDialog(
            title = stringResource(R.string.mesh_leave_title),
            message = stringResource(R.string.mesh_leave_msg, label),
            confirmText = stringResource(R.string.mesh_action_leave),
            isDestructive = true,
            onDismiss = { onUpdateModals(modals.copy(leaveTarget = null)) },
            onConfirm = {
                onUpdateModals(modals.copy(leaveTarget = null))
                actions.leaveNetwork(networkId = id)
            },
        )
    }
    val ownerKeyCopiedMsg = stringResource(R.string.mesh_owner_key_copied)
    val clipboardCopiedMsg = stringResource(R.string.copied_clipboard_msg)
    uiState.pendingOwnerKeyReveal?.let { created ->
        OwnerKeyRevealDialog(
            created = created,
            onDismiss = actions::dismissOwnerKeyReveal,
            onCopied = { onShowMessage(ownerKeyCopiedMsg) },
            onContinueAddDevice = {
                actions.dismissOwnerKeyReveal()
                onUpdateModals(modals.copy(inviteInitialRole = "own", modalError = null))
            },
        )
    }
    uiState.pendingShareCode?.let { display ->
        MeshCodeQrDialog(
            display = display,
            onDismiss = actions::dismissShareCode,
            onCopied = { onShowMessage(clipboardCopiedMsg) },
        )
    }
}

internal data class PeerRowLabels(
    val selfLabel: String = "本机",
    val offlineLabel: String = "离线",
    val awaitingHandshakeLabel: String = "等待首次握手",
    val directLabel: String = "直连",
    val relayLabel: String = "中转",
    val guestShareLabel: String = "访客分享",
    val exitEligibleLabel: String = "可用作出口",
    val defaultRoleLabel: String = "设备",
)

internal fun formatPeerLinkTrailing(
    isSelf: Boolean,
    link: MeshPeerLink?,
    labels: PeerRowLabels = PeerRowLabels(),
    node: MeshPeerNode = MeshPeerNode(name = "peer", inside = "10.0.0.2"),
    inNetwork: Boolean = true,
): String =
    when (MeshDiagnostics.resolvePeerStatus(node = node, isSelf = isSelf, inNetwork = inNetwork, link = link)) {
        MeshPeerStatus.SELF -> labels.selfLabel
        MeshPeerStatus.AWAITING_HANDSHAKE -> labels.awaitingHandshakeLabel
        MeshPeerStatus.OFFLINE -> labels.offlineLabel
        MeshPeerStatus.ONLINE_RELAY ->
            if (!link?.by.isNullOrBlank()) {
                "${link!!.rttMs.roundToInt()} ms · 经 ${link.by} 中转"
            } else {
                "${link!!.rttMs.roundToInt()} ms · ${labels.relayLabel}"
            }
        MeshPeerStatus.ONLINE_DIRECT -> "${link!!.rttMs.roundToInt()} ms · ${labels.directLabel}"
    }

internal fun formatPeerSupportingLine(
    node: MeshPeerNode,
    isSelf: Boolean,
    isShare: Boolean,
    labels: PeerRowLabels = PeerRowLabels(),
): String {
    val role =
        when {
            isShare || node.guest -> labels.guestShareLabel
            isSelf -> labels.selfLabel
            node.isExitEligible() -> labels.exitEligibleLabel
            else -> ""
        }
    val ip = node.inside.trim()
    return when {
        ip.isNotEmpty() && role.isNotEmpty() -> "$ip · $role"
        ip.isNotEmpty() -> ip
        role.isNotEmpty() -> role
        else -> labels.defaultRoleLabel
    }
}
