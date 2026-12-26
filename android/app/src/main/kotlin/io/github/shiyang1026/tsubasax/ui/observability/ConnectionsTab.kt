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
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Close
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import io.github.shiyang1026.tsubasax.model.ConnectionSnapshotItem
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.components.ConfirmActionDialog
import io.github.shiyang1026.tsubasax.ui.components.EmptyStateCard
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.viewmodel.ConnectionFilter
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions
import java.util.Locale

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ConnectionsTab(
    uiState: MainUiState,
    actions: ObservabilityAndSettingsActions,
) {
    var searchQuery by rememberSaveable { mutableStateOf("") }
    var filter by rememberSaveable { mutableStateOf(ConnectionFilter.ALL) }
    var selectedConnection by remember { mutableStateOf<ConnectionSnapshotItem?>(null) }
    var quickRuleTargetDomain by remember { mutableStateOf<String?>(null) }
    var showCloseAllConfirm by remember { mutableStateOf(false) }

    val filtered =
        remember(uiState.connectionsSnapshot.connections, searchQuery, filter) {
            filterConnections(uiState.connectionsSnapshot.connections, searchQuery, filter)
        }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        item(key = "conn_controls") {
            ConnectionsToolbar(
                searchQuery = searchQuery,
                filter = filter,
                hasConnections = uiState.connectionsSnapshot.connections.isNotEmpty(),
                onSearchChange = { searchQuery = it },
                onFilterChange = { filter = it },
                onRequestCloseAll = { showCloseAllConfirm = true },
            )
        }

        if (filtered.isEmpty()) {
            item(key = "conn_empty") {
                EmptyStateCard(
                    title = if (uiState.runtimeStatus.isConnected) "暂无匹配的活跃连接" else "隧道未连接",
                    description =
                        if (uiState.runtimeStatus.isConnected) {
                            "当前筛选条件下没有活跃连接。"
                        } else {
                            "启动 VPN 隧道后可实时查看所有连接详情、命中规则与流量。"
                        },
                )
            }
        } else {
            items(filtered, key = { it.id }) { item ->
                ConnectionListItem(
                    item = item,
                    onClick = { selectedConnection = item },
                )
            }
        }
    }

    ConnectionsDialogsHost(
        selectedConnection = selectedConnection,
        quickRuleTargetDomain = quickRuleTargetDomain,
        showCloseAllConfirm = showCloseAllConfirm,
        totalConnections = uiState.connectionsSnapshot.totalCount,
        actions = actions,
        onDismissConnection = { selectedConnection = null },
        onOpenQuickRule = { domain ->
            selectedConnection = null
            quickRuleTargetDomain = domain
        },
        onDismissQuickRule = { quickRuleTargetDomain = null },
        onDismissCloseAll = { showCloseAllConfirm = false },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ConnectionsDialogsHost(
    selectedConnection: ConnectionSnapshotItem?,
    quickRuleTargetDomain: String?,
    showCloseAllConfirm: Boolean,
    totalConnections: Int,
    actions: ObservabilityAndSettingsActions,
    onDismissConnection: () -> Unit,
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
            title = "断开全部活跃连接",
            message = "确认立即中断当前全部 $totalConnections 条活跃连接吗？",
            confirmText = "确认断开",
            isDestructive = true,
            onDismiss = onDismissCloseAll,
            onConfirm = {
                actions.closeAllConnections()
                onDismissCloseAll()
            },
        )
    }
}

@Composable
private fun ConnectionsToolbar(
    searchQuery: String,
    filter: ConnectionFilter,
    hasConnections: Boolean,
    onSearchChange: (String) -> Unit,
    onFilterChange: (ConnectionFilter) -> Unit,
    onRequestCloseAll: () -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        OutlinedTextField(
            value = searchQuery,
            onValueChange = onSearchChange,
            modifier = Modifier.fillMaxWidth(),
            singleLine = true,
            placeholder = { Text("按域名、IP、规则或出口搜索连接") },
            leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
                FilterChip(
                    selected = filter == ConnectionFilter.ALL,
                    onClick = { onFilterChange(ConnectionFilter.ALL) },
                    label = { Text("全部") },
                )
                FilterChip(
                    selected = filter == ConnectionFilter.PROXY,
                    onClick = { onFilterChange(ConnectionFilter.PROXY) },
                    label = { Text("代理") },
                )
                FilterChip(
                    selected = filter == ConnectionFilter.DIRECT,
                    onClick = { onFilterChange(ConnectionFilter.DIRECT) },
                    label = { Text("直连") },
                )
            }
            TextButton(enabled = hasConnections, onClick = onRequestCloseAll) {
                Text("断开全部", color = MaterialTheme.colorScheme.error)
            }
        }
    }
}

@Composable
private fun ConnectionListItem(
    item: ConnectionSnapshotItem,
    onClick: () -> Unit,
) {
    val target = item.host.ifBlank { item.destinationIp }.ifBlank { "未知目标" }
    val chainSummary = formatDisplayChains(item.chains).ifBlank { "未知出口" }

    SectionCard(modifier = Modifier.clickable(onClick = onClick)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = "$target:${item.destinationPort}",
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            Text(
                text = item.network.uppercase(Locale.US),
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.primary,
            )
        }
        Text(
            text = "出口：$chainSummary",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
            maxLines = 1,
            overflow = TextOverflow.Ellipsis,
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = item.rule.ifBlank { "默认规则" },
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
                modifier = Modifier.weight(1f),
            )
            val trafficSummary =
                "上 ${TrafficFormatter.formatBytes(item.upload)} / " +
                    "下 ${TrafficFormatter.formatBytes(item.download)}"
            Text(
                text = trafficSummary,
                style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
private fun ConnectionDetailSheetContent(
    conn: ConnectionSnapshotItem,
    onCloseSingle: () -> Unit,
    onCreateRule: (String) -> Unit,
) {
    val targetHost = conn.host.ifBlank { conn.destinationIp }
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Md),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
    ) {
        Text(
            text = "连接详情",
            style = MaterialTheme.typography.titleMedium,
            fontWeight = FontWeight.SemiBold,
        )
        DetailRow("目标主机", "$targetHost:${conn.destinationPort}")
        DetailRow("目标 IP", "${conn.destinationIp}:${conn.destinationPort}")
        DetailRow("来源地址", "${conn.sourceIp}:${conn.sourcePort}")
        DetailRow("传输协议", conn.network.uppercase(Locale.US))
        DetailRow("命中规则", conn.rule.ifBlank { "默认规则" })
        DetailRow("出口链", formatDisplayChains(conn.chains).ifBlank { "-" })
        DetailRow("上行流量", TrafficFormatter.formatBytes(conn.upload))
        DetailRow("下行流量", TrafficFormatter.formatBytes(conn.download))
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
                    Text("为该域名新建规则")
                }
            }
            OutlinedButton(
                onClick = onCloseSingle,
                modifier = Modifier.weight(1f),
            ) {
                Icon(Icons.Filled.Close, contentDescription = null)
                Text(" 断开此连接")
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
            Triple(TsubasaConstants.GROUP_DEFAULT, false, "代理"),
            Triple(TsubasaConstants.OUTBOUND_DIRECT, false, "直连"),
            Triple(TsubasaConstants.OUTBOUND_BLOCK, true, "拦截"),
        )

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("为域名新建规则") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                Text(
                    text = "目标域名后缀：$domain",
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
                    Text("立即切断匹配的存量连接", style = MaterialTheme.typography.bodySmall)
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
                Text("创建规则")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("取消")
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
            else -> suffix.uppercase(Locale.US)
        }
    return base to label
}

internal fun filterConnections(
    connections: List<ConnectionSnapshotItem>,
    query: String,
    filter: ConnectionFilter,
): List<ConnectionSnapshotItem> {
    val needle = query.trim().lowercase(Locale.ROOT)
    return connections.filter { conn ->
        val isDirect =
            conn.chains.any { it.equals(TsubasaConstants.OUTBOUND_DIRECT, ignoreCase = true) }
        val modeMatch =
            when (filter) {
                ConnectionFilter.ALL -> true
                ConnectionFilter.DIRECT -> isDirect
                ConnectionFilter.PROXY -> !isDirect
            }
        if (!modeMatch) return@filter false
        if (needle.isEmpty()) return@filter true
        conn.host.lowercase(Locale.ROOT).contains(needle) ||
            conn.destinationIp.lowercase(Locale.ROOT).contains(needle) ||
            conn.rule.lowercase(Locale.ROOT).contains(needle) ||
            conn.chains.any { it.lowercase(Locale.ROOT).contains(needle) }
    }
}
