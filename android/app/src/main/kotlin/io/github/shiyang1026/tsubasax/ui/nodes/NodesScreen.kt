package io.github.shiyang1026.tsubasax.ui.nodes

import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.horizontalScroll
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.ExperimentalLayoutApi
import androidx.compose.foundation.layout.FlowRow
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Sort
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ContentPaste
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.QrCode2
import androidx.compose.material.icons.filled.QrCodeScanner
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Speed
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.model.AppCustomGroup
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.GroupInfo
import io.github.shiyang1026.tsubasax.model.SubscriptionProfile
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.qr.QrScannerDialog
import io.github.shiyang1026.tsubasax.qr.QrShareDialog
import io.github.shiyang1026.tsubasax.ui.components.EmptyStateCard
import io.github.shiyang1026.tsubasax.ui.components.LatencyBadge
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXRadius
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.NodeAndSubscriptionActions
import kotlinx.coroutines.launch
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale

private val BUILTIN_GROUP_ORDER =
    listOf(
        TsubasaConstants.GROUP_DEFAULT,
        TsubasaConstants.GROUP_AI,
        TsubasaConstants.GROUP_DIRECT_CN,
        TsubasaConstants.GROUP_AUTO,
        TsubasaConstants.GROUP_FALLBACK,
    )

private data class NodesDialogState(
    val editingNode: AppNodeInput? = null,
    val showCreateNode: Boolean = false,
    val showBulkImport: Boolean = false,
    val showQrScanner: Boolean = false,
    val sharingNode: Pair<String, String>? = null,
    val editingSub: SubscriptionProfile? = null,
    val showCreateSub: Boolean = false,
    val editingGroup: AppCustomGroup? = null,
    val showCreateGroup: Boolean = false,
)

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NodesScreen(
    uiState: MainUiState,
    actions: NodeAndSubscriptionActions,
    onShowMessage: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    var selectedSegment by rememberSaveable { mutableIntStateOf(0) }
    var searchQuery by rememberSaveable { mutableStateOf("") }
    var sortByLatency by rememberSaveable { mutableStateOf(false) }
    var dialogs by remember { mutableStateOf(NodesDialogState()) }
    val scope = rememberCoroutineScope()

    Column(modifier = modifier.fillMaxSize()) {
        SingleChoiceSegmentedButtonRow(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Sm),
        ) {
            listOf("策略组", "节点与订阅").forEachIndexed { idx, label ->
                SegmentedButton(
                    selected = selectedSegment == idx,
                    onClick = { selectedSegment = idx },
                    shape = SegmentedButtonDefaults.itemShape(index = idx, count = 2),
                ) {
                    Text(label)
                }
            }
        }

        if (selectedSegment == 0) {
            PolicyGroupsContent(
                uiState = uiState,
                searchQuery = searchQuery,
                sortByLatency = sortByLatency,
                onSearchChange = { searchQuery = it },
                onToggleSort = { sortByLatency = !sortByLatency },
                onTestAll = { actions.testLatency(null) },
                onTestGroup = { tag -> actions.testLatency(tag) },
                onSelectMember = actions::selectGroupMember,
                onCreateGroup = { dialogs = dialogs.copy(showCreateGroup = true) },
                onEditGroup = { dialogs = dialogs.copy(editingGroup = it) },
                onDeleteGroup = actions::deleteCustomGroup,
            )
        } else {
            NodesAndSubscriptionsContent(
                uiState = uiState,
                onOpenBulkImport = { dialogs = dialogs.copy(showBulkImport = true) },
                onOpenQrScanner = { dialogs = dialogs.copy(showQrScanner = true) },
                onOpenCreateNode = { dialogs = dialogs.copy(showCreateNode = true) },
                onOpenCreateSub = { dialogs = dialogs.copy(showCreateSub = true) },
                onRefreshSub = actions::refreshSubscription,
                onEditSub = { dialogs = dialogs.copy(editingSub = it) },
                onDeleteSub = actions::deleteSubscription,
                onEditNode = { dialogs = dialogs.copy(editingNode = it) },
                onDeleteNode = actions::deleteManualNode,
                onShareNode = { node ->
                    scope.launch {
                        actions
                            .formatNodeShareUri(node)
                            .onSuccess { uri -> dialogs = dialogs.copy(sharingNode = node.name to uri) }
                            .onFailure { err -> onShowMessage("生成分享链接失败: ${err.message ?: "核心未就绪"}") }
                    }
                },
            )
        }
    }

    NodesDialogsHost(
        uiState = uiState,
        dialogs = dialogs,
        actions = actions,
        onShowMessage = onShowMessage,
        onUpdateDialogs = { dialogs = it },
    )
}

@Composable
private fun NodesDialogsHost(
    uiState: MainUiState,
    dialogs: NodesDialogState,
    actions: NodeAndSubscriptionActions,
    onShowMessage: (String) -> Unit,
    onUpdateDialogs: (NodesDialogState) -> Unit,
) {
    if (dialogs.showCreateNode || dialogs.editingNode != null) {
        NodeEditorDialog(
            initial = dialogs.editingNode,
            onDismiss = { onUpdateDialogs(dialogs.copy(showCreateNode = false, editingNode = null)) },
            onSave = { node, origName ->
                actions.saveManualNode(node, origName)
                onUpdateDialogs(dialogs.copy(showCreateNode = false, editingNode = null))
            },
        )
    }
    if (dialogs.showBulkImport) {
        BulkImportDialog(
            onDismiss = { onUpdateDialogs(dialogs.copy(showBulkImport = false)) },
            onImport = { text ->
                actions.importBulkText(text)
                onUpdateDialogs(dialogs.copy(showBulkImport = false))
            },
            onScanQr = { onUpdateDialogs(dialogs.copy(showBulkImport = false, showQrScanner = true)) },
        )
    }
    if (dialogs.showQrScanner) {
        QrScannerDialog(
            onDismiss = { onUpdateDialogs(dialogs.copy(showQrScanner = false)) },
            onResult = { payload ->
                onUpdateDialogs(dialogs.copy(showQrScanner = false))
                actions.importBulkText(payload)
            },
            onError = onShowMessage,
        )
    }
    dialogs.sharingNode?.let { (name, uri) ->
        QrShareDialog(
            nodeName = name,
            uri = uri,
            onDismiss = { onUpdateDialogs(dialogs.copy(sharingNode = null)) },
            onCopied = { onShowMessage("已复制节点分享链接") },
        )
    }
    NodesSubAndGroupDialogs(uiState, dialogs, actions, onUpdateDialogs)
}

@Composable
private fun NodesSubAndGroupDialogs(
    uiState: MainUiState,
    dialogs: NodesDialogState,
    actions: NodeAndSubscriptionActions,
    onUpdateDialogs: (NodesDialogState) -> Unit,
) {
    if (dialogs.showCreateSub || dialogs.editingSub != null) {
        SubscriptionEditorDialog(
            initial = dialogs.editingSub,
            onDismiss = { onUpdateDialogs(dialogs.copy(showCreateSub = false, editingSub = null)) },
            onSave = { name, url, cadence, enabled, id ->
                actions.saveSubscription(name, url, cadence, enabled, id)
                onUpdateDialogs(dialogs.copy(showCreateSub = false, editingSub = null))
            },
        )
    }
    if (dialogs.showCreateGroup || dialogs.editingGroup != null) {
        val allCandidateOutbounds =
            remember(uiState.config) {
                buildList {
                    add(TsubasaConstants.OUTBOUND_DIRECT)
                    addAll(BUILTIN_GROUP_ORDER)
                    addAll(uiState.config.allActiveNodes().map { it.name })
                }.distinct()
            }
        CustomGroupEditorDialog(
            initial = dialogs.editingGroup,
            availableOutbounds = allCandidateOutbounds,
            onDismiss = { onUpdateDialogs(dialogs.copy(showCreateGroup = false, editingGroup = null)) },
            onSave = { group, origTag ->
                actions.saveCustomGroup(group, origTag)
                onUpdateDialogs(dialogs.copy(showCreateGroup = false, editingGroup = null))
            },
        )
    }
}

@Composable
private fun PolicyGroupsContent(
    uiState: MainUiState,
    searchQuery: String,
    sortByLatency: Boolean,
    onSearchChange: (String) -> Unit,
    onToggleSort: () -> Unit,
    onTestAll: () -> Unit,
    onTestGroup: (String) -> Unit,
    onSelectMember: (String, String) -> Unit,
    onCreateGroup: () -> Unit,
    onEditGroup: (AppCustomGroup) -> Unit,
    onDeleteGroup: (String) -> Unit,
) {
    val displayGroups = remember(uiState.config, uiState.groupsSnapshot) { buildDisplayGroups(uiState) }
    val customGroupMap = remember(uiState.config.customGroups) { uiState.config.customGroups.associateBy { it.tag } }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        item(key = "group_toolbar") {
            PolicyGroupsToolbar(
                searchQuery = searchQuery,
                sortByLatency = sortByLatency,
                isTestingAll = uiState.isTestingLatency && uiState.testingGroupTag == null,
                isTestingAny = uiState.isTestingLatency,
                onSearchChange = onSearchChange,
                onToggleSort = onToggleSort,
                onTestAll = onTestAll,
                onCreateGroup = onCreateGroup,
            )
        }

        if (!uiState.hasActiveNodes) {
            item(key = "no_nodes_for_groups") {
                EmptyStateCard(
                    title = "暂无可用节点",
                    description = "请切换至“节点与订阅”分段添加手动节点或订阅，策略组将自动填充候选出口。",
                )
            }
        }

        items(displayGroups, key = { it.tag }) { group ->
            PolicyGroupCard(
                group = group,
                customDefinition = customGroupMap[group.tag],
                delays = uiState.nodeDelaysMs + group.delays,
                searchQuery = searchQuery,
                sortByLatency = sortByLatency,
                isTesting = uiState.isTestingLatency && uiState.testingGroupTag == group.tag,
                onTestGroup = { onTestGroup(group.tag) },
                onSelectMember = { member -> onSelectMember(group.tag, member) },
                onEditGroup = { customGroupMap[group.tag]?.let(onEditGroup) },
                onDeleteGroup = { onDeleteGroup(group.tag) },
            )
        }
    }
}

@Composable
private fun PolicyGroupsToolbar(
    searchQuery: String,
    sortByLatency: Boolean,
    isTestingAll: Boolean,
    isTestingAny: Boolean,
    onSearchChange: (String) -> Unit,
    onToggleSort: () -> Unit,
    onTestAll: () -> Unit,
    onCreateGroup: () -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        OutlinedTextField(
            value = searchQuery,
            onValueChange = onSearchChange,
            modifier = Modifier.fillMaxWidth(),
            singleLine = true,
            placeholder = { Text("搜索策略组内的节点名称") },
            leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
        )
        Row(
            modifier = Modifier.fillMaxWidth().horizontalScroll(rememberScrollState()),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
            verticalAlignment = Alignment.CenterVertically,
        ) {
            FilterChip(
                selected = sortByLatency,
                onClick = onToggleSort,
                label = { Text("按延迟排序", maxLines = 1, softWrap = false) },
                leadingIcon = {
                    Icon(
                        imageVector = Icons.AutoMirrored.Filled.Sort,
                        contentDescription = null,
                        modifier = Modifier.size(16.dp),
                    )
                },
            )
            OutlinedButton(
                onClick = onTestAll,
                enabled = !isTestingAny,
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
            ) {
                if (isTestingAll) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                } else {
                    Icon(Icons.Filled.Speed, contentDescription = null, modifier = Modifier.size(16.dp))
                }
                Text(text = " 全部测速", maxLines = 1, softWrap = false)
            }
            OutlinedButton(
                onClick = onCreateGroup,
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
            ) {
                Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(16.dp))
                Text(text = " 新建组", maxLines = 1, softWrap = false)
            }
        }
    }
}

@Composable
private fun PolicyGroupCard(
    group: GroupInfo,
    customDefinition: AppCustomGroup?,
    delays: Map<String, Int>,
    searchQuery: String,
    sortByLatency: Boolean,
    isTesting: Boolean,
    onTestGroup: () -> Unit,
    onSelectMember: (String) -> Unit,
    onEditGroup: () -> Unit,
    onDeleteGroup: () -> Unit,
) {
    val selectable = isSelectablePolicyGroup(group)
    val needle = searchQuery.trim().lowercase(Locale.ROOT)
    val members =
        remember(group.all, delays, needle, sortByLatency) {
            val filtered =
                if (needle.isEmpty()) {
                    group.all
                } else {
                    group.all.filter { it.lowercase(Locale.ROOT).contains(needle) }
                }
            if (sortByLatency) {
                filtered.sortedBy { name ->
                    val ms = delays[name]
                    if (ms == null || ms <= 0) Int.MAX_VALUE else ms
                }
            } else {
                filtered
            }
        }

    SectionCard(
        title = group.tag,
        trailing = {
            Row(verticalAlignment = Alignment.CenterVertically) {
                Text(
                    text = groupTypeLabel(group.type),
                    style = MaterialTheme.typography.labelMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                IconButton(onClick = onTestGroup, enabled = !isTesting) {
                    if (isTesting) {
                        CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                    } else {
                        Icon(Icons.Filled.Speed, contentDescription = "测试 ${group.tag} 延迟")
                    }
                }
                if (customDefinition != null) {
                    IconButton(onClick = onEditGroup) {
                        Icon(Icons.Filled.Edit, contentDescription = "编辑策略组 ${group.tag}")
                    }
                    IconButton(onClick = onDeleteGroup) {
                        Icon(Icons.Filled.Delete, contentDescription = "删除策略组 ${group.tag}")
                    }
                }
            }
        },
    ) {
        if (group.now.isNotBlank()) {
            val statusText =
                if (selectable) {
                    "当前选中：${group.now}"
                } else {
                    "当前选中：${group.now}（自动策略 · 只读）"
                }
            Text(
                text = statusText,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.primary,
            )
        }
        if (members.isEmpty()) {
            Text(
                text = "没有匹配的候选成员",
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        } else {
            NodeMemberTwoColumnGrid(
                members = members,
                selectedMember = group.now,
                delays = delays,
                selectable = selectable,
                onSelectMember = onSelectMember,
            )
        }
    }
}

@Composable
private fun NodeMemberTwoColumnGrid(
    members: List<String>,
    selectedMember: String,
    delays: Map<String, Int>,
    selectable: Boolean,
    onSelectMember: (String) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        members.chunked(2).forEach { rowItems ->
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
            ) {
                rowItems.forEach { member ->
                    NodeMemberTile(
                        name = member,
                        delayMs = delays[member],
                        selected = member == selectedMember,
                        selectable = selectable,
                        onClick = { onSelectMember(member) },
                        modifier = Modifier.weight(1f),
                    )
                }
                if (rowItems.size == 1) {
                    Spacer(modifier = Modifier.weight(1f))
                }
            }
        }
    }
}

@Composable
private fun NodeMemberTile(
    name: String,
    delayMs: Int?,
    selected: Boolean,
    selectable: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    Surface(
        shape = RoundedCornerShape(TsubasaXRadius.Tile),
        color =
            if (selected) {
                MaterialTheme.colorScheme.primaryContainer
            } else {
                MaterialTheme.colorScheme.surfaceContainerHigh
            },
        border =
            if (selected) {
                BorderStroke(1.5.dp, MaterialTheme.colorScheme.primary)
            } else {
                null
            },
        modifier =
            modifier
                .heightIn(min = 56.dp)
                .then(if (selectable) Modifier.clickable(onClick = onClick) else Modifier),
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(horizontal = 12.dp, vertical = 10.dp),
            verticalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            Text(
                text = name,
                style = MaterialTheme.typography.bodyMedium,
                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Normal,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            LatencyBadge(delayMs = delayMs)
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun NodesAndSubscriptionsContent(
    uiState: MainUiState,
    onOpenBulkImport: () -> Unit,
    onOpenQrScanner: () -> Unit,
    onOpenCreateNode: () -> Unit,
    onOpenCreateSub: () -> Unit,
    onRefreshSub: (String) -> Unit,
    onEditSub: (SubscriptionProfile) -> Unit,
    onDeleteSub: (String) -> Unit,
    onEditNode: (AppNodeInput) -> Unit,
    onDeleteNode: (String) -> Unit,
    onShareNode: (AppNodeInput) -> Unit,
) {
    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        item(key = "quick_import_actions") {
            QuickImportActionsRow(
                onOpenBulkImport = onOpenBulkImport,
                onOpenQrScanner = onOpenQrScanner,
                onOpenCreateNode = onOpenCreateNode,
                onOpenCreateSub = onOpenCreateSub,
            )
        }
        item(key = "subs_header") {
            Text(
                text = "订阅列表（${uiState.config.subscriptions.size}）",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
            )
        }
        if (uiState.config.subscriptions.isEmpty()) {
            item(key = "subs_empty") {
                EmptyStateCard(
                    title = "暂无订阅",
                    description = "添加远程订阅链接以自动同步节点列表并查看流量配额与到期时间。",
                )
            }
        } else {
            items(uiState.config.subscriptions, key = { it.id }) { sub ->
                SubscriptionCard(
                    subscription = sub,
                    isRefreshing = sub.id in uiState.refreshingSubscriptionIds,
                    onRefresh = { onRefreshSub(sub.id) },
                    onEdit = { onEditSub(sub) },
                    onDelete = { onDeleteSub(sub.id) },
                )
            }
        }
        item(key = "manual_nodes_header") {
            Text(
                text = "手动节点（${uiState.config.manualNodes.size}）",
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
            )
        }
        if (uiState.config.manualNodes.isEmpty()) {
            item(key = "manual_nodes_empty") {
                EmptyStateCard(
                    title = "暂无手动节点",
                    description = "可点击上方粘贴 tsubasa:// 链接、扫描二维码或手动填写节点信息。",
                )
            }
        } else {
            items(uiState.config.manualNodes, key = { it.name }) { node ->
                ManualNodeCard(
                    node = node,
                    delayMs = uiState.nodeDelaysMs[node.name],
                    onShare = { onShareNode(node) },
                    onEdit = { onEditNode(node) },
                    onDelete = { onDeleteNode(node.name) },
                )
            }
        }
    }
}

@OptIn(ExperimentalLayoutApi::class)
@Composable
private fun QuickImportActionsRow(
    onOpenBulkImport: () -> Unit,
    onOpenQrScanner: () -> Unit,
    onOpenCreateNode: () -> Unit,
    onOpenCreateSub: () -> Unit,
) {
    FlowRow(
        horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
    ) {
        Button(onClick = onOpenBulkImport) {
            Icon(Icons.Filled.ContentPaste, contentDescription = null, modifier = Modifier.size(18.dp))
            Text(" 粘贴导入")
        }
        OutlinedButton(onClick = onOpenQrScanner) {
            Icon(Icons.Filled.QrCodeScanner, contentDescription = null, modifier = Modifier.size(18.dp))
            Text(" 扫码导入")
        }
        OutlinedButton(onClick = onOpenCreateNode) {
            Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(18.dp))
            Text(" 手动节点")
        }
        OutlinedButton(onClick = onOpenCreateSub) {
            Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(18.dp))
            Text(" 新增订阅")
        }
    }
}

@Composable
private fun SubscriptionCard(
    subscription: SubscriptionProfile,
    isRefreshing: Boolean,
    onRefresh: () -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
) {
    SectionCard(
        title = subscription.name,
        trailing = {
            Row {
                IconButton(onClick = onRefresh, enabled = !isRefreshing) {
                    if (isRefreshing) {
                        CircularProgressIndicator(modifier = Modifier.size(18.dp), strokeWidth = 2.dp)
                    } else {
                        Icon(Icons.Filled.Refresh, contentDescription = "刷新订阅 ${subscription.name}")
                    }
                }
                IconButton(onClick = onEdit) {
                    Icon(Icons.Filled.Edit, contentDescription = "编辑订阅 ${subscription.name}")
                }
                IconButton(onClick = onDelete) {
                    Icon(Icons.Filled.Delete, contentDescription = "删除订阅 ${subscription.name}")
                }
            }
        },
    ) {
        val statusLine =
            buildString {
                append(if (subscription.enabled) "已启用" else "已停用")
                append(" · 节点 ${subscription.nodes.size} 个 · 周期 ")
                append(cadenceLabel(subscription.cadence))
            }
        Text(
            text = statusLine,
            style = MaterialTheme.typography.bodySmall.tabularNumbers(),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        subscription.userinfo?.let { info ->
            val ratio = info.usageRatio?.toFloat()
            if (ratio != null) {
                LinearProgressIndicator(
                    progress = { ratio },
                    modifier = Modifier.fillMaxWidth(),
                )
            }
            val usageLine =
                buildString {
                    info.usedBytes?.let { append("已用 ${TrafficFormatter.formatBytes(it)}") }
                    info.totalBytes?.let { append(" / 总量 ${TrafficFormatter.formatBytes(it)}") }
                    info.expireEpochSeconds?.let { exp ->
                        if (isNotEmpty()) append(" · ")
                        append("到期 ${formatEpochDate(exp)}")
                    }
                }
            if (usageLine.isNotEmpty()) {
                Text(
                    text = usageLine,
                    style = MaterialTheme.typography.labelMedium.tabularNumbers(),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
        subscription.lastUpdatedAt?.let { updatedAt ->
            Text(
                text = "最近更新：$updatedAt",
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        subscription.lastError?.takeIf { it.isNotBlank() }?.let { err ->
            Text(
                text = "最近错误：$err",
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.error,
            )
        }
    }
}

@Composable
private fun ManualNodeCard(
    node: AppNodeInput,
    delayMs: Int?,
    onShare: () -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
) {
    SectionCard {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f), verticalArrangement = Arrangement.spacedBy(2.dp)) {
                Text(
                    text = node.name,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = "${node.server} · ${(node.transport ?: "udp").uppercase(Locale.US)}",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
            }
            LatencyBadge(delayMs = delayMs)
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.End,
        ) {
            TextButton(onClick = onShare) {
                Icon(Icons.Filled.QrCode2, contentDescription = null, modifier = Modifier.size(16.dp))
                Text(" 二维码")
            }
            TextButton(onClick = onEdit) {
                Text("编辑")
            }
            TextButton(onClick = onDelete) {
                Text("删除", color = MaterialTheme.colorScheme.error)
            }
        }
    }
}

private fun buildDisplayGroups(uiState: MainUiState): List<GroupInfo> {
    val customOrder = uiState.config.customGroups.map { it.tag }
    if (uiState.groupsSnapshot.groups.isNotEmpty()) {
        return sortDisplayGroups(uiState.groupsSnapshot.groups, customOrder)
    }
    val nodeNames = uiState.config.allActiveNodes().map { it.name }
    val builtIns =
        BUILTIN_GROUP_ORDER.map { tag ->
            val members =
                when (tag) {
                    TsubasaConstants.GROUP_DIRECT_CN -> listOf(TsubasaConstants.OUTBOUND_DIRECT) + nodeNames
                    TsubasaConstants.GROUP_DEFAULT ->
                        listOf(TsubasaConstants.GROUP_AUTO, TsubasaConstants.GROUP_FALLBACK) + nodeNames
                    else -> nodeNames
                }
            val type =
                when (tag) {
                    TsubasaConstants.GROUP_AUTO -> "urltest"
                    TsubasaConstants.GROUP_FALLBACK -> "fallback"
                    else -> "selector"
                }
            GroupInfo(
                tag = tag,
                type = type,
                displayType = groupTypeLabel(type),
                now = uiState.config.selectedMembers[tag] ?: members.firstOrNull().orEmpty(),
                all = members,
            )
        }
    val customs =
        uiState.config.customGroups.map { custom ->
            val selectedNow =
                uiState.config.selectedMembers[custom.tag]
                    ?: custom.default
                    ?: custom.outbounds.firstOrNull().orEmpty()
            GroupInfo(
                tag = custom.tag,
                type = custom.type,
                displayType = groupTypeLabel(custom.type),
                now = selectedNow,
                all = custom.outbounds,
            )
        }
    return sortDisplayGroups(builtIns + customs, customOrder)
}

internal fun isSelectablePolicyGroup(group: GroupInfo): Boolean = group.type.equals("selector", ignoreCase = true)

internal fun sortDisplayGroups(
    groups: List<GroupInfo>,
    customGroupOrder: List<String>,
): List<GroupInfo> {
    val builtInRanks = BUILTIN_GROUP_ORDER.withIndex().associate { it.value to it.index }
    val customRanks = customGroupOrder.withIndex().associate { it.value to (BUILTIN_GROUP_ORDER.size + it.index) }
    val fallbackRank = BUILTIN_GROUP_ORDER.size + customGroupOrder.size
    return groups.sortedWith(
        compareBy<GroupInfo> { builtInRanks[it.tag] ?: customRanks[it.tag] ?: fallbackRank }
            .thenBy { it.tag },
    )
}

private fun groupTypeLabel(type: String): String =
    when (type.lowercase(Locale.ROOT)) {
        "urltest" -> "自动测速"
        "fallback" -> "故障转移"
        "loadbalance" -> "负载均衡"
        else -> "手动选择"
    }

private fun cadenceLabel(cadence: String): String =
    when (cadence.lowercase(Locale.ROOT)) {
        "manual" -> "手动"
        "weekly" -> "每周"
        else -> "每日"
    }

private fun formatEpochDate(epochSeconds: Long): String =
    try {
        DateTimeFormatter
            .ofPattern("yyyy-MM-dd", Locale.US)
            .withZone(ZoneId.systemDefault())
            .format(Instant.ofEpochSecond(epochSeconds))
    } catch (_: Exception) {
        epochSeconds.toString()
    }
