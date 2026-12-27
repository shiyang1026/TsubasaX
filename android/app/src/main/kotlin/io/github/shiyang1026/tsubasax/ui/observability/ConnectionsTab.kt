package io.github.shiyang1026.tsubasax.ui.observability

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.ModalBottomSheet
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.ConnectionGroupSummary
import io.github.shiyang1026.tsubasax.model.ConnectionGrouper
import io.github.shiyang1026.tsubasax.model.ConnectionSnapshotItem
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.components.ConfirmActionDialog
import io.github.shiyang1026.tsubasax.ui.components.EmptyStateCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.viewmodel.ConnectionFilter
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions
import java.util.Locale

private enum class ConnectionsViewMode(
    val labelRes: Int,
) {
    DETAIL(R.string.connections_view_detail),
    BY_APP(R.string.connections_view_by_app),
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConnectionsTab(
    uiState: MainUiState,
    actions: ObservabilityAndSettingsActions,
) {
    var searchQuery by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(ConnectionFilter.ALL) }
    var viewMode by rememberSaveable { mutableStateOf(ConnectionsViewMode.DETAIL) }
    var expandedGroups by remember { mutableStateOf(emptySet<String>()) }
    var selectedConnection by remember { mutableStateOf<ConnectionSnapshotItem?>(null) }
    var pendingCloseGroup by remember { mutableStateOf<ConnectionGroupSummary?>(null) }
    var quickRuleTargetDomain by remember { mutableStateOf<String?>(null) }
    var showCloseAllConfirm by remember { mutableStateOf(false) }

    val filtered =
        remember(uiState.connectionsSnapshot.connections, searchQuery, filter) {
            filterConnections(uiState.connectionsSnapshot.connections, searchQuery, filter)
        }
    val grouped =
        remember(filtered, viewMode) {
            if (viewMode == ConnectionsViewMode.BY_APP) {
                ConnectionGrouper.groupConnections(filtered)
            } else {
                emptyList()
            }
        }

    ConnectionsListBody(
        isConnected = uiState.runtimeStatus.isConnected,
        hasAnyConnections = uiState.connectionsSnapshot.connections.isNotEmpty(),
        searchQuery = searchQuery,
        filter = filter,
        viewMode = viewMode,
        filtered = filtered,
        grouped = grouped,
        expandedGroups = expandedGroups,
        onSearchChange = { searchQuery = it },
        onFilterChange = { filter = it },
        onViewModeChange = { viewMode = it },
        onRequestCloseAll = { showCloseAllConfirm = true },
        onSelectConnection = { selectedConnection = it },
        onToggleGroupExpanded = { key ->
            expandedGroups =
                if (key in expandedGroups) expandedGroups - key else expandedGroups + key
        },
        onRequestCloseGroup = { pendingCloseGroup = it },
    )

    ConnectionsDialogsHost(
        selectedConnection = selectedConnection,
        pendingCloseGroup = pendingCloseGroup,
        quickRuleTargetDomain = quickRuleTargetDomain,
        showCloseAllConfirm = showCloseAllConfirm,
        totalConnections = uiState.connectionsSnapshot.totalCount,
        actions = actions,
        onDismissConnection = { selectedConnection = null },
        onDismissCloseGroup = { pendingCloseGroup = null },
        onOpenQuickRule = { domain ->
            selectedConnection = null
            quickRuleTargetDomain = domain
        },
        onDismissQuickRule = { quickRuleTargetDomain = null },
        onDismissCloseAll = { showCloseAllConfirm = false },
    )
}

@Composable
private fun ConnectionsListBody(
    isConnected: Boolean,
    hasAnyConnections: Boolean,
    searchQuery: String,
    filter: ConnectionFilter,
    viewMode: ConnectionsViewMode,
    filtered: List<ConnectionSnapshotItem>,
    grouped: List<ConnectionGroupSummary>,
    expandedGroups: Set<String>,
    onSearchChange: (String) -> Unit,
    onFilterChange: (ConnectionFilter) -> Unit,
    onViewModeChange: (ConnectionsViewMode) -> Unit,
    onRequestCloseAll: () -> Unit,
    onSelectConnection: (ConnectionSnapshotItem) -> Unit,
    onToggleGroupExpanded: (String) -> Unit,
    onRequestCloseGroup: (ConnectionGroupSummary) -> Unit,
) {
    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(bottom = TsubasaXSpacing.Lg),
    ) {
        item(key = "conn_controls") {
            ConnectionsToolbar(
                searchQuery = searchQuery,
                filter = filter,
                viewMode = viewMode,
                hasConnections = hasAnyConnections,
                onSearchChange = onSearchChange,
                onFilterChange = onFilterChange,
                onViewModeChange = onViewModeChange,
                onRequestCloseAll = onRequestCloseAll,
            )
            HorizontalDivider()
        }

        if (filtered.isEmpty()) {
            item(key = "conn_empty") {
                ConnectionsEmptyPlaceholder(isConnected = isConnected)
            }
        } else if (viewMode == ConnectionsViewMode.DETAIL) {
            items(filtered, key = { it.id }) { item ->
                ConnectionListItem(
                    item = item,
                    onClick = { onSelectConnection(item) },
                )
                HorizontalDivider()
            }
        } else {
            groupedConnectionItems(
                grouped = grouped,
                expandedGroups = expandedGroups,
                onToggleGroupExpanded = onToggleGroupExpanded,
                onRequestCloseGroup = onRequestCloseGroup,
                onSelectConnection = onSelectConnection,
            )
        }
    }
}

private fun LazyListScope.groupedConnectionItems(
    grouped: List<ConnectionGroupSummary>,
    expandedGroups: Set<String>,
    onToggleGroupExpanded: (String) -> Unit,
    onRequestCloseGroup: (ConnectionGroupSummary) -> Unit,
    onSelectConnection: (ConnectionSnapshotItem) -> Unit,
) {
    grouped.forEach { group ->
        val isExpanded = group.key in expandedGroups
        item(key = "group:${group.key}", contentType = "connection_group") {
            ConnectionGroupRow(
                group = group,
                expanded = isExpanded,
                onToggleExpanded = { onToggleGroupExpanded(group.key) },
                onRequestCloseGroup = { onRequestCloseGroup(group) },
            )
            if (!isExpanded) {
                HorizontalDivider()
            }
        }
        if (isExpanded) {
            items(
                items = group.connections,
                key = { "${group.key}:${it.id}" },
                contentType = { "connection_group_child" },
            ) { conn ->
                HorizontalDivider(modifier = Modifier.padding(start = TsubasaXSpacing.Lg))
                GroupedConnectionChildRow(
                    item = conn,
                    onClick = { onSelectConnection(conn) },
                )
            }
            item(key = "group_end:${group.key}", contentType = "divider") {
                HorizontalDivider()
            }
        }
    }
}

@Composable
private fun ConnectionsEmptyPlaceholder(isConnected: Boolean) {
    Column(modifier = Modifier.padding(TsubasaXSpacing.Lg)) {
        EmptyStateCard(
            title =
                stringResource(
                    if (isConnected) {
                        R.string.connections_empty_connected_title
                    } else {
                        R.string.connections_empty_disconnected_title
                    },
                ),
            description =
                stringResource(
                    if (isConnected) {
                        R.string.connections_empty_connected_desc
                    } else {
                        R.string.connections_empty_disconnected_desc
                    },
                ),
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ConnectionsDialogsHost(
    selectedConnection: ConnectionSnapshotItem?,
    pendingCloseGroup: ConnectionGroupSummary?,
    quickRuleTargetDomain: String?,
    showCloseAllConfirm: Boolean,
    totalConnections: Int,
    actions: ObservabilityAndSettingsActions,
    onDismissConnection: () -> Unit,
    onDismissCloseGroup: () -> Unit,
    onOpenQuickRule: (String) -> Unit,
    onDismissQuickRule: () -> Unit,
    onDismissCloseAll: () -> Unit,
) {
    selectedConnection?.let { conn ->
        ModalBottomSheet(onDismissRequest = onDismissConnection) {
            ConnectionDetailSheetContent(
                conn = conn,
                onCloseSingle = {
                    actions.closeConnection(conn.id)
                    onDismissConnection()
                },
                onCreateRule = onOpenQuickRule,
            )
        }
    }

    pendingCloseGroup?.let { group ->
        val msg = stringResource(R.string.connections_close_group_msg, group.displayName, group.connectionCount)
        ConfirmActionDialog(
            title = stringResource(R.string.connections_close_group_title),
            message = msg,
            confirmText = stringResource(R.string.connections_confirm_disconnect),
            isDestructive = true,
            onDismiss = onDismissCloseGroup,
            onConfirm = {
                actions.connectionGroups.closeGroup(group.displayName, group.connectionIds)
                onDismissCloseGroup()
            },
        )
    }

    quickRuleTargetDomain?.let { domain ->
        QuickDomainRuleDialog(
            domain = domain,
            onDismiss = onDismissQuickRule,
            onConfirm = { outbound, reject, closeMatching ->
                actions.addQuickDomainRule(domain, outbound, reject, closeMatching)
                onDismissQuickRule()
            },
        )
    }

    if (showCloseAllConfirm) {
        ConfirmActionDialog(
            title = stringResource(R.string.connections_close_all_title),
            message = stringResource(R.string.connections_close_all_msg, totalConnections),
            confirmText = stringResource(R.string.connections_confirm_disconnect),
            isDestructive = true,
            onDismiss = onDismissCloseAll,
            onConfirm = {
                actions.closeAllConnections()
                onDismissCloseAll()
            },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ConnectionsToolbar(
    searchQuery: String,
    filter: ConnectionFilter,
    viewMode: ConnectionsViewMode,
    hasConnections: Boolean,
    onSearchChange: (String) -> Unit,
    onFilterChange: (ConnectionFilter) -> Unit,
    onViewModeChange: (ConnectionsViewMode) -> Unit,
    onRequestCloseAll: () -> Unit,
) {
    val modes = ConnectionsViewMode.entries
    Column(
        modifier = Modifier.padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Md),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
    ) {
        OutlinedTextField(
            value = searchQuery,
            onValueChange = onSearchChange,
            modifier = Modifier.fillMaxWidth(),
            singleLine = true,
            placeholder = { Text(stringResource(R.string.connections_search_hint)) },
            leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
        )
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            modes.forEachIndexed { idx, mode ->
                SegmentedButton(
                    selected = viewMode == mode,
                    onClick = { onViewModeChange(mode) },
                    shape = SegmentedButtonDefaults.itemShape(index = idx, count = modes.size),
                ) {
                    Text(stringResource(mode.labelRes))
                }
            }
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
                FilterChip(
                    selected = filter == ConnectionFilter.ALL,
                    onClick = { onFilterChange(ConnectionFilter.ALL) },
                    label = { Text(stringResource(R.string.connections_filter_all)) },
                )
                FilterChip(
                    selected = filter == ConnectionFilter.PROXY,
                    onClick = { onFilterChange(ConnectionFilter.PROXY) },
                    label = { Text(stringResource(R.string.connections_filter_proxy)) },
                )
                FilterChip(
                    selected = filter == ConnectionFilter.DIRECT,
                    onClick = { onFilterChange(ConnectionFilter.DIRECT) },
                    label = { Text(stringResource(R.string.connections_filter_direct)) },
                )
            }
            TextButton(enabled = hasConnections, onClick = onRequestCloseAll) {
                Text(stringResource(R.string.connections_disconnect_all), color = MaterialTheme.colorScheme.error)
            }
        }
    }
}

@Composable
private fun ConnectionListItem(
    item: ConnectionSnapshotItem,
    onClick: () -> Unit,
) {
    val target =
        item.host
            .ifBlank { item.destinationIp }
            .ifBlank { stringResource(R.string.connections_unknown_target) }
    val chainSummary =
        formatDisplayChains(item.chains).ifBlank { stringResource(R.string.connections_unknown_outbound) }
    val processName = item.resolvedProcessName()
    val ruleLabel = item.rule.ifBlank { stringResource(R.string.connections_default_rule) }
    val trafficSummary =
        stringResource(
            R.string.connections_traffic_up_down,
            TrafficFormatter.formatBytes(item.upload),
            TrafficFormatter.formatBytes(item.download),
        )
    val metaPrefix = if (processName.isNotEmpty()) "$processName · " else ""
    val outboundLine = stringResource(R.string.connections_outbound_meta, metaPrefix, chainSummary)

    ListItem(
        modifier = Modifier.clickable(onClick = onClick),
        headlineContent = {
            Text(
                text = "$target:${item.destinationPort}",
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        supportingContent = {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = outboundLine,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = "$ruleLabel · $trafficSummary",
                    style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        },
        trailingContent = {
            Text(
                text = item.network.uppercase(Locale.ROOT),
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.primary,
            )
        },
    )
}

@Composable
private fun ConnectionGroupRow(
    group: ConnectionGroupSummary,
    expanded: Boolean,
    onToggleExpanded: () -> Unit,
    onRequestCloseGroup: () -> Unit,
) {
    val outboundDisplay = formatDisplayChains(listOf(group.primaryOutbound)).ifBlank { group.primaryOutbound }
    val trafficLine =
        stringResource(
            R.string.connections_group_traffic,
            TrafficFormatter.formatBytes(group.totalBytes),
            TrafficFormatter.formatBytes(group.totalUpload),
            TrafficFormatter.formatBytes(group.totalDownload),
        )
    val ruleOutboundLine =
        stringResource(
            R.string.connections_group_rule_outbound,
            group.primaryRule,
            outboundDisplay,
        )

    ListItem(
        modifier = Modifier.fillMaxWidth().clickable(onClick = onToggleExpanded),
        headlineContent = {
            Text(
                text =
                    stringResource(
                        R.string.connections_group_title_count,
                        group.displayName,
                        group.connectionCount,
                    ),
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        supportingContent = {
            Column(verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = trafficLine,
                    style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = ruleOutboundLine,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
        },
        trailingContent = {
            ConnectionGroupTrailingActions(
                displayName = group.displayName,
                expanded = expanded,
                onRequestCloseGroup = onRequestCloseGroup,
            )
        },
    )
}

@Composable
private fun ConnectionGroupTrailingActions(
    displayName: String,
    expanded: Boolean,
    onRequestCloseGroup: () -> Unit,
) {
    Row(verticalAlignment = Alignment.CenterVertically) {
        IconButton(onClick = onRequestCloseGroup) {
            Icon(
                imageVector = Icons.Filled.Close,
                contentDescription = stringResource(R.string.connections_cd_close_group, displayName),
                tint = MaterialTheme.colorScheme.error,
            )
        }
        Icon(
            imageVector = if (expanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
            contentDescription =
                stringResource(
                    if (expanded) {
                        R.string.connections_cd_collapse_group
                    } else {
                        R.string.connections_cd_expand_group
                    },
                ),
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

@Composable
private fun GroupedConnectionChildRow(
    item: ConnectionSnapshotItem,
    onClick: () -> Unit,
) {
    val target =
        item.host
            .ifBlank { item.destinationIp }
            .ifBlank { stringResource(R.string.connections_unknown_target) }
    val chainSummary =
        formatDisplayChains(item.chains).ifBlank { stringResource(R.string.connections_unknown_outbound) }
    val traffic =
        stringResource(
            R.string.connections_traffic_up_down,
            TrafficFormatter.formatBytes(item.upload),
            TrafficFormatter.formatBytes(item.download),
        )

    ListItem(
        modifier = Modifier.clickable(onClick = onClick).padding(start = TsubasaXSpacing.Md),
        headlineContent = {
            Text(
                text = "$target:${item.destinationPort}",
                style = MaterialTheme.typography.bodyMedium,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        supportingContent = {
            Text(
                text = "$chainSummary · $traffic",
                style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        },
        trailingContent = {
            Text(
                text = item.network.uppercase(Locale.ROOT),
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.primary,
            )
        },
    )
}

@Composable
private fun ConnectionDetailSheetContent(
    conn: ConnectionSnapshotItem,
    onCloseSingle: () -> Unit,
    onCreateRule: (String) -> Unit,
) {
    val targetHost = conn.host.ifBlank { conn.destinationIp }
    val processName = conn.resolvedProcessName()
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Md),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
    ) {
        Text(
            text = stringResource(R.string.connections_detail_title),
            style = MaterialTheme.typography.titleMedium,
            fontWeight = FontWeight.SemiBold,
        )
        if (processName.isNotEmpty()) {
            DetailRow(stringResource(R.string.connections_detail_app), processName)
        }
        DetailRow(stringResource(R.string.connections_detail_host), "$targetHost:${conn.destinationPort}")
        DetailRow(stringResource(R.string.connections_detail_ip), "${conn.destinationIp}:${conn.destinationPort}")
        DetailRow(stringResource(R.string.connections_detail_source), "${conn.sourceIp}:${conn.sourcePort}")
        DetailRow(stringResource(R.string.connections_detail_protocol), conn.network.uppercase(Locale.ROOT))
        DetailRow(
            stringResource(R.string.connections_detail_rule),
            conn.rule.ifBlank { stringResource(R.string.connections_default_rule) },
        )
        DetailRow(stringResource(R.string.connections_detail_chain), formatDisplayChains(conn.chains).ifBlank { "-" })
        DetailRow(stringResource(R.string.connections_detail_upload), TrafficFormatter.formatBytes(conn.upload))
        DetailRow(stringResource(R.string.connections_detail_download), TrafficFormatter.formatBytes(conn.download))
        HorizontalDivider()
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            if (conn.host.isNotBlank()) {
                Button(
                    onClick = { onCreateRule(conn.host) },
                    modifier = Modifier.weight(1f),
                ) {
                    Text(stringResource(R.string.connections_action_create_rule))
                }
            }
            OutlinedButton(
                onClick = onCloseSingle,
                modifier = Modifier.weight(1f),
            ) {
                Icon(Icons.Filled.Close, contentDescription = null)
                Text(" ${stringResource(R.string.connections_action_close_single)}")
            }
        }
    }
}

@Composable
private fun DetailRow(
    label: String,
    value: String,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Text(
            text = value,
            style = MaterialTheme.typography.bodySmall.tabularNumbers(),
            fontWeight = FontWeight.Medium,
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun QuickDomainRuleDialog(
    domain: String,
    onDismiss: () -> Unit,
    onConfirm: (outbound: String, reject: Boolean, closeMatching: Boolean) -> Unit,
) {
    var actionIdx by remember { mutableStateOf(0) }
    var closeMatching by remember { mutableStateOf(true) }
    val choices =
        listOf(
            Triple(TsubasaConstants.GROUP_DEFAULT, false, stringResource(R.string.connections_quick_rule_proxy)),
            Triple(TsubasaConstants.OUTBOUND_DIRECT, false, stringResource(R.string.connections_quick_rule_direct)),
            Triple(TsubasaConstants.OUTBOUND_BLOCK, true, stringResource(R.string.connections_quick_rule_block)),
        )

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.connections_quick_rule_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                Text(
                    text = stringResource(R.string.connections_quick_rule_domain, domain),
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.Medium,
                )
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    choices.forEachIndexed { idx, (_, _, label) ->
                        SegmentedButton(
                            selected = actionIdx == idx,
                            onClick = { actionIdx = idx },
                            shape = SegmentedButtonDefaults.itemShape(idx, choices.size),
                        ) {
                            Text(label)
                        }
                    }
                }
                Row(
                    modifier = Modifier.fillMaxWidth().clickable { closeMatching = !closeMatching },
                    verticalAlignment = Alignment.CenterVertically,
                ) {
                    Checkbox(checked = closeMatching, onCheckedChange = { closeMatching = it })
                    Text(
                        stringResource(R.string.connections_quick_rule_close_matching),
                        style = MaterialTheme.typography.bodySmall,
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val (outbound, reject, _) = choices[actionIdx]
                    onConfirm(outbound, reject, closeMatching)
                },
            ) {
                Text(stringResource(R.string.connections_quick_rule_confirm))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}

internal fun formatDisplayChains(chains: List<String>): String {
    if (chains.isEmpty()) return ""
    val collapsed = mutableListOf<String>()
    var idx = 0
    while (idx < chains.size) {
        val raw = chains[idx].trim()
        if (raw.isEmpty()) {
            idx++
            continue
        }
        val synthetic = parseSyntheticOutbound(raw)
        if (synthetic != null) {
            val (baseName, transportLabel) = synthetic
            val nextRaw = chains.getOrNull(idx + 1)?.trim()
            if (nextRaw != null && nextRaw.equals(baseName, ignoreCase = false)) {
                idx++
            }
            val display = "$baseName ($transportLabel)"
            if (collapsed.lastOrNull() != display) {
                collapsed.add(display)
            }
        } else if (collapsed.lastOrNull() != raw) {
            collapsed.add(raw)
        }
        idx++
    }
    return collapsed.joinToString(" -> ")
}

private fun parseSyntheticOutbound(tag: String): Pair<String, String>? {
    val sep = tag.indexOf("::")
    if (sep <= 0 || sep + 2 >= tag.length) return null
    val base = tag.substring(0, sep)
    val suffix = tag.substring(sep + 2).lowercase(Locale.ROOT)
    val label =
        when (suffix) {
            "tsubasa", "udp" -> "UDP"
            "anytls" -> "AnyTLS"
            "tcp" -> "TCP"
            "faketcp" -> "FakeTCP"
            else -> suffix.uppercase(Locale.ROOT)
        }
    return base to label
}

internal fun filterConnections(
    connections: List<ConnectionSnapshotItem>,
    query: String,
    filter: ConnectionFilter,
): List<ConnectionSnapshotItem> {
    val needle = query.trim()
    return connections.filter { conn ->
        val isDirect =
            conn.chains.any { it.equals(TsubasaConstants.OUTBOUND_DIRECT, ignoreCase = true) }
        val modeMatch =
            when (filter) {
                ConnectionFilter.ALL -> true
                ConnectionFilter.DIRECT -> isDirect
                ConnectionFilter.PROXY -> !isDirect
            }
        modeMatch && matchesConnectionQuery(conn, needle)
    }
}

private fun matchesConnectionQuery(
    conn: ConnectionSnapshotItem,
    needle: String,
): Boolean {
    if (needle.isEmpty()) return true
    val matchesTarget =
        conn.resolvedProcessName().contains(needle, ignoreCase = true) ||
            conn.host.contains(needle, ignoreCase = true) ||
            conn.destinationIp.contains(needle, ignoreCase = true)
    if (matchesTarget) return true
    return conn.rule.contains(needle, ignoreCase = true) ||
        conn.chains.any { it.contains(needle, ignoreCase = true) }
}
