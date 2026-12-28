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
import androidx.compose.foundation.lazy.LazyListScope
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
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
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
    val context = LocalContext.current
    Column(modifier = modifier.fillMaxSize()) {
        NodesSegmentBar(
            selectedSegment = selectedSegment,
            onSelect = { selectedSegment = it },
        )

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
                            .onFailure { err ->
                                val detail = err.message ?: context.getString(R.string.nodes_core_not_ready)
                                onShowMessage(context.getString(R.string.nodes_share_uri_failed, detail))
                            }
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

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun NodesSegmentBar(
    selectedSegment: Int,
    onSelect: (Int) -> Unit,
) {
    val labels =
        listOf(
            stringResource(R.string.nodes_seg_groups),
            stringResource(R.string.nodes_seg_sources),
        )
    SingleChoiceSegmentedButtonRow(
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Sm),
    ) {
        labels.forEachIndexed { idx, label ->
            SegmentedButton(
                selected = selectedSegment == idx,
                onClick = { onSelect(idx) },
                shape = SegmentedButtonDefaults.itemShape(index = idx, count = 2),
            ) {
                Text(label)
            }
        }
    }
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
    val shareCopiedMsg = stringResource(R.string.nodes_share_copied)
    dialogs.sharingNode?.let { (name, uri) ->
        QrShareDialog(
            nodeName = name,
            uri = uri,
            onDismiss = { onUpdateDialogs(dialogs.copy(sharingNode = null)) },
            onCopied = { onShowMessage(shareCopiedMsg) },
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
                    title = stringResource(R.string.nodes_empty_groups_title),
                    description = stringResource(R.string.nodes_empty_groups_desc),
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
            placeholder = { Text(stringResource(R.string.nodes_search_hint)) },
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
                label = { Text(stringResource(R.string.nodes_sort_latency), maxLines = 1, softWrap = false) },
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
                Text(text = " ${stringResource(R.string.nodes_test_all)}", maxLines = 1, softWrap = false)
            }
            OutlinedButton(
                onClick = onCreateGroup,
                contentPadding = PaddingValues(horizontal = 12.dp, vertical = 8.dp),
            ) {
                Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(16.dp))
                Text(text = " ${stringResource(R.string.nodes_create_group)}", maxLines = 1, softWrap = false)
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
    val members =
        remember(group.all, delays, searchQuery, sortByLatency) {
            filterAndSortGroupMembers(group.all, delays, searchQuery, sortByLatency)
        }

    SectionCard(
        title = group.tag,
        trailing = {
            PolicyGroupCardTrailing(
                group = group,
                isCustom = customDefinition != null,
                isTesting = isTesting,
                onTestGroup = onTestGroup,
                onEditGroup = onEditGroup,
                onDeleteGroup = onDeleteGroup,
            )
        },
    ) {
        if (group.now.isNotBlank()) {
            val statusText =
                stringResource(
                    if (selectable) R.string.nodes_group_selected else R.string.nodes_group_selected_auto,
                    group.now,
                )
            Text(
                text = statusText,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.primary,
            )
        }
        if (members.isEmpty()) {
            Text(
                text = stringResource(R.string.nodes_group_no_matches),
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

private fun filterAndSortGroupMembers(
    allMembers: List<String>,
    delays: Map<String, Int>,
    searchQuery: String,
    sortByLatency: Boolean,
): List<String> {
    val needle = searchQuery.trim()
    val filtered =
        if (needle.isEmpty()) {
            allMembers
        } else {
            allMembers.filter { it.contains(needle, ignoreCase = true) }
        }
    return if (sortByLatency) {
        filtered.sortedBy { name ->
            val ms = delays[name]
            if (ms == null || ms <= 0) Int.MAX_VALUE else ms
        }
    } else {
        filtered
    }
}

@Composable
private fun PolicyGroupCardTrailing(
    group: GroupInfo,
    isCustom: Boolean,
    isTesting: Boolean,
    onTestGroup: () -> Unit,
    onEditGroup: () -> Unit,
    onDeleteGroup: () -> Unit,
) {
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
                Icon(
                    Icons.Filled.Speed,
                    contentDescription = stringResource(R.string.nodes_cd_test_group, group.tag),
                )
            }
        }
        if (isCustom) {
            IconButton(onClick = onEditGroup) {
                Icon(
                    Icons.Filled.Edit,
                    contentDescription = stringResource(R.string.nodes_cd_edit_group, group.tag),
                )
            }
            IconButton(onClick = onDeleteGroup) {
                Icon(
                    Icons.Filled.Delete,
                    contentDescription = stringResource(R.string.nodes_cd_delete_group, group.tag),
                )
            }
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
                text = stringResource(R.string.nodes_subs_header, uiState.config.subscriptions.size),
                style = MaterialTheme.typography.titleMedium,
                fontWeight = FontWeight.SemiBold,
            )
        }
        if (uiState.config.subscriptions.isEmpty()) {
            item(key = "subs_empty") {
                EmptyStateCard(
                    title = stringResource(R.string.nodes_subs_empty_title),
                    description = stringResource(R.string.nodes_subs_empty_desc),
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
        manualNodesSectionItems(
            manualNodes = uiState.config.manualNodes,
            nodeDelaysMs = uiState.nodeDelaysMs,
            onShareNode = onShareNode,
            onEditNode = onEditNode,
            onDeleteNode = onDeleteNode,
        )
    }
}

private fun LazyListScope.manualNodesSectionItems(
    manualNodes: List<AppNodeInput>,
    nodeDelaysMs: Map<String, Int>,
    onShareNode: (AppNodeInput) -> Unit,
    onEditNode: (AppNodeInput) -> Unit,
    onDeleteNode: (String) -> Unit,
) {
    item(key = "manual_nodes_header") {
        Text(
            text = stringResource(R.string.nodes_manual_header, manualNodes.size),
            style = MaterialTheme.typography.titleMedium,
            fontWeight = FontWeight.SemiBold,
        )
    }
    if (manualNodes.isEmpty()) {
        item(key = "manual_nodes_empty") {
            EmptyStateCard(
                title = stringResource(R.string.nodes_manual_empty_title),
                description = stringResource(R.string.nodes_manual_empty_desc),
            )
        }
    } else {
        items(manualNodes, key = { it.name }) { node ->
            ManualNodeCard(
                node = node,
                delayMs = nodeDelaysMs[node.name],
                onShare = { onShareNode(node) },
                onEdit = { onEditNode(node) },
                onDelete = { onDeleteNode(node.name) },
            )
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
            Text(" ${stringResource(R.string.nodes_action_paste)}")
        }
        OutlinedButton(onClick = onOpenQrScanner) {
            Icon(Icons.Filled.QrCodeScanner, contentDescription = null, modifier = Modifier.size(18.dp))
            Text(" ${stringResource(R.string.nodes_action_scan)}")
        }
        OutlinedButton(onClick = onOpenCreateNode) {
            Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(18.dp))
            Text(" ${stringResource(R.string.nodes_action_manual)}")
        }
        OutlinedButton(onClick = onOpenCreateSub) {
            Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(18.dp))
            Text(" ${stringResource(R.string.nodes_action_add_sub)}")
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
                        Icon(
                            Icons.Filled.Refresh,
                            contentDescription = stringResource(R.string.nodes_cd_refresh_sub, subscription.name),
                        )
                    }
                }
                IconButton(onClick = onEdit) {
                    Icon(
                        Icons.Filled.Edit,
                        contentDescription = stringResource(R.string.nodes_cd_edit_sub, subscription.name),
                    )
                }
                IconButton(onClick = onDelete) {
                    Icon(
                        Icons.Filled.Delete,
                        contentDescription = stringResource(R.string.nodes_cd_delete_sub, subscription.name),
                    )
                }
            }
        },
    ) {
        val stateLabel =
            stringResource(if (subscription.enabled) R.string.status_enabled else R.string.status_disabled)
        val statusLine =
            stringResource(
                R.string.nodes_sub_status,
                stateLabel,
                subscription.nodes.size,
                cadenceLabel(subscription.cadence),
            )
        Text(
            text = statusLine,
            style = MaterialTheme.typography.bodySmall.tabularNumbers(),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        SubscriptionUsageSection(subscription = subscription)
        subscription.lastUpdatedAt?.let { updatedAt ->
            Text(
                text = stringResource(R.string.nodes_sub_updated, updatedAt),
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        subscription.lastError?.takeIf { it.isNotBlank() }?.let { err ->
            Text(
                text = stringResource(R.string.nodes_sub_error, err),
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.error,
            )
        }
    }
}

@Composable
private fun SubscriptionUsageSection(subscription: SubscriptionProfile) {
    val info = subscription.userinfo ?: return
    val ratio = info.usageRatio?.toFloat()
    if (ratio != null) {
        LinearProgressIndicator(
            progress = { ratio },
            modifier = Modifier.fillMaxWidth(),
        )
    }
    val usageParts =
        buildList {
            val usedText =
                info.usedBytes?.let {
                    stringResource(R.string.nodes_sub_used, TrafficFormatter.formatBytes(it))
                }
            val totalText =
                info.totalBytes?.let {
                    stringResource(R.string.nodes_sub_total, TrafficFormatter.formatBytes(it))
                }
            when {
                usedText != null && totalText != null -> add("$usedText / $totalText")
                usedText != null -> add(usedText)
                totalText != null -> add(totalText)
            }
            info.expireEpochSeconds?.let { exp ->
                add(stringResource(R.string.nodes_sub_expire, formatEpochDate(exp)))
            }
        }
    if (usageParts.isNotEmpty()) {
        Text(
            text = usageParts.joinToString(" · "),
            style = MaterialTheme.typography.labelMedium.tabularNumbers(),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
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
                val lookSummary = formatNodeLookSummary(look = node.look, sni = node.sni)
                val subtitle = formatManualNodeSubtitle(node = node, lookSummary = lookSummary)
                Text(
                    text = node.name,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                    maxLines = 1,
                    overflow = TextOverflow.Ellipsis,
                )
                Text(
                    text = subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    maxLines = 2,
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
                Text(" ${stringResource(R.string.nodes_action_qr)}")
            }
            TextButton(onClick = onEdit) {
                Text(stringResource(R.string.action_edit))
            }
            TextButton(onClick = onDelete) {
                Text(stringResource(R.string.action_delete), color = MaterialTheme.colorScheme.error)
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

@Composable
private fun groupTypeLabel(type: String): String =
    stringResource(
        when (type.lowercase(Locale.ROOT)) {
            "urltest" -> R.string.nodes_group_type_urltest
            "fallback" -> R.string.nodes_group_type_fallback
            "loadbalance" -> R.string.nodes_group_type_loadbalance
            else -> R.string.nodes_group_type_selector
        },
    )

@Composable
private fun cadenceLabel(cadence: String): String =
    stringResource(
        when (cadence.lowercase(Locale.ROOT)) {
            "manual" -> R.string.nodes_cadence_manual
            "weekly" -> R.string.nodes_cadence_weekly
            else -> R.string.nodes_cadence_daily
        },
    )

private fun formatEpochDate(epochSeconds: Long): String =
    try {
        DateTimeFormatter
            .ofPattern("yyyy-MM-dd", Locale.ROOT)
            .withZone(ZoneId.systemDefault())
            .format(Instant.ofEpochSecond(epochSeconds))
    } catch (_: Exception) {
        epochSeconds.toString()
    }
