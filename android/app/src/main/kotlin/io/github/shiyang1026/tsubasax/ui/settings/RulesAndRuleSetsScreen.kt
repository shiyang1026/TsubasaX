package io.github.shiyang1026.tsubasax.ui.settings

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.LazyListScope
import androidx.compose.foundation.lazy.itemsIndexed
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Add
import androidx.compose.material.icons.filled.ArrowDownward
import androidx.compose.material.icons.filled.ArrowUpward
import androidx.compose.material.icons.filled.Delete
import androidx.compose.material.icons.filled.Edit
import androidx.compose.material.icons.filled.Refresh
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.AppCustomRuleSet
import io.github.shiyang1026.tsubasax.model.AppUserRule
import io.github.shiyang1026.tsubasax.model.RulesetRecord
import io.github.shiyang1026.tsubasax.model.StoredUserRule
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.components.EmptyStateCard
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions
import java.time.Instant
import java.time.ZoneId
import java.time.format.DateTimeFormatter
import java.util.Locale
import java.util.UUID

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun RulesAndRuleSetsScreen(
    uiState: MainUiState,
    actions: ObservabilityAndSettingsActions,
    onBack: () -> Unit,
) {
    var editingRule by remember { mutableStateOf<StoredUserRule?>(null) }
    var showCreateRule by remember { mutableStateOf(false) }
    var editingRuleSet by remember { mutableStateOf<AppCustomRuleSet?>(null) }
    var showCreateRuleSet by remember { mutableStateOf(false) }

    LaunchedEffect(Unit) {
        actions.refreshRulesetStatus()
    }

    val recordMap = remember(uiState.rulesetRecords) { uiState.rulesetRecords.associateBy { it.tag } }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.rules_screen_title)) },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(
                            Icons.AutoMirrored.Filled.ArrowBack,
                            contentDescription = stringResource(R.string.action_back_settings),
                        )
                    }
                },
            )
        },
    ) { innerPadding ->
        RulesAndRuleSetsList(
            uiState = uiState,
            recordMap = recordMap,
            actions = actions,
            onCreateRule = { showCreateRule = true },
            onEditRule = { editingRule = it },
            onCreateRuleSet = { showCreateRuleSet = true },
            onEditRuleSet = { editingRuleSet = it },
            modifier = Modifier.fillMaxSize().padding(innerPadding),
        )
    }

    RulesDialogsHost(
        showCreateRule = showCreateRule,
        editingRule = editingRule,
        showCreateRuleSet = showCreateRuleSet,
        editingRuleSet = editingRuleSet,
        actions = actions,
        onCloseRuleDialog = {
            showCreateRule = false
            editingRule = null
        },
        onCloseRuleSetDialog = {
            showCreateRuleSet = false
            editingRuleSet = null
        },
    )
}

@Composable
private fun RulesDialogsHost(
    showCreateRule: Boolean,
    editingRule: StoredUserRule?,
    showCreateRuleSet: Boolean,
    editingRuleSet: AppCustomRuleSet?,
    actions: ObservabilityAndSettingsActions,
    onCloseRuleDialog: () -> Unit,
    onCloseRuleSetDialog: () -> Unit,
) {
    if (showCreateRule || editingRule != null) {
        UserRuleEditorDialog(
            initial = editingRule,
            onDismiss = onCloseRuleDialog,
            onSave = { saved ->
                actions.saveUserRule(saved)
                onCloseRuleDialog()
            },
        )
    }
    if (showCreateRuleSet || editingRuleSet != null) {
        CustomRuleSetEditorDialog(
            initial = editingRuleSet,
            onDismiss = onCloseRuleSetDialog,
            onSave = { rs, origTag ->
                actions.saveCustomRuleSet(rs, origTag)
                onCloseRuleSetDialog()
            },
        )
    }
}

@Composable
private fun RulesAndRuleSetsList(
    uiState: MainUiState,
    recordMap: Map<String, RulesetRecord>,
    actions: ObservabilityAndSettingsActions,
    onCreateRule: () -> Unit,
    onEditRule: (StoredUserRule) -> Unit,
    onCreateRuleSet: () -> Unit,
    onEditRuleSet: (AppCustomRuleSet) -> Unit,
    modifier: Modifier = Modifier,
) {
    LazyColumn(
        modifier = modifier,
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        item(key = "user_rules_header") {
            SectionActionHeader(
                stringResource(R.string.rules_user_header, uiState.config.userRules.size),
                " ${stringResource(R.string.rules_add_rule)}",
                onCreateRule,
            )
        }
        if (uiState.config.userRules.isEmpty()) {
            item(key = "user_rules_empty") {
                EmptyStateCard(
                    stringResource(R.string.rules_user_empty_title),
                    stringResource(R.string.rules_user_empty_desc),
                )
            }
        } else {
            itemsIndexed(uiState.config.userRules, key = { _, item -> item.id }) { idx, item ->
                UserRuleRowCard(
                    item = item,
                    canMoveUp = idx > 0,
                    canMoveDown = idx < uiState.config.userRules.lastIndex,
                    onToggle = { enabled -> actions.toggleUserRule(item.id, enabled) },
                    onMoveUp = { actions.moveUserRule(item.id, -1) },
                    onMoveDown = { actions.moveUserRule(item.id, 1) },
                    onEdit = { onEditRule(item) },
                    onDelete = { actions.deleteUserRule(item.id) },
                )
            }
        }
        item(key = "builtin_rulesets_card") {
            BuiltinRulesetsCard(
                recordMap = recordMap,
                isSyncing = uiState.isSyncingRulesets,
                onSyncAll = { actions.syncRulesets(emptyList()) },
            )
        }
        customRuleSetsSectionItems(
            customRuleSets = uiState.config.customRuleSets,
            recordMap = recordMap,
            isSyncing = uiState.isSyncingRulesets,
            onCreateRuleSet = onCreateRuleSet,
            onSync = { tag -> actions.syncRulesets(listOf(tag)) },
            onEditRuleSet = onEditRuleSet,
            onDeleteRuleSet = actions::deleteCustomRuleSet,
        )
    }
}

private fun LazyListScope.customRuleSetsSectionItems(
    customRuleSets: List<AppCustomRuleSet>,
    recordMap: Map<String, RulesetRecord>,
    isSyncing: Boolean,
    onCreateRuleSet: () -> Unit,
    onSync: (String) -> Unit,
    onEditRuleSet: (AppCustomRuleSet) -> Unit,
    onDeleteRuleSet: (String) -> Unit,
) {
    item(key = "custom_rulesets_header") {
        SectionActionHeader(
            stringResource(R.string.rules_custom_sets_header, customRuleSets.size),
            " ${stringResource(R.string.rules_add_set)}",
            onCreateRuleSet,
        )
    }
    if (customRuleSets.isEmpty()) {
        item(key = "custom_rulesets_empty") {
            EmptyStateCard(
                stringResource(R.string.rules_custom_sets_empty_title),
                stringResource(R.string.rules_custom_sets_empty_desc),
            )
        }
    } else {
        itemsIndexed(customRuleSets, key = { _, rs -> rs.tag }) { _, rs ->
            CustomRuleSetCard(
                ruleSet = rs,
                record = recordMap[rs.tag],
                isSyncing = isSyncing,
                onSync = { onSync(rs.tag) },
                onEdit = { onEditRuleSet(rs) },
                onDelete = { onDeleteRuleSet(rs.tag) },
            )
        }
    }
}

@Composable
private fun SectionActionHeader(
    title: String,
    actionLabel: String,
    onAction: () -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.SpaceBetween,
        verticalAlignment = Alignment.CenterVertically,
    ) {
        Text(text = title, style = MaterialTheme.typography.titleMedium, fontWeight = FontWeight.SemiBold)
        OutlinedButton(onClick = onAction) {
            Icon(Icons.Filled.Add, contentDescription = null, modifier = Modifier.size(16.dp))
            Text(actionLabel)
        }
    }
}

@Composable
private fun UserRuleRowCard(
    item: StoredUserRule,
    canMoveUp: Boolean,
    canMoveDown: Boolean,
    onToggle: (Boolean) -> Unit,
    onMoveUp: () -> Unit,
    onMoveDown: () -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
) {
    val targetLabel =
        if (item.rule.reject) {
            stringResource(R.string.rules_action_block_full)
        } else {
            item.rule.outbound
                .orEmpty()
                .ifBlank { TsubasaConstants.GROUP_DEFAULT }
        }
    val actionPrefix = stringResource(R.string.rules_row_action, targetLabel)
    SectionCard {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = "${item.rule.kind ?: "DOMAIN-SUFFIX"}: ${item.rule.pattern.orEmpty()}",
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    text = actionPrefix + if (item.note.isNotBlank()) " · ${item.note}" else "",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Switch(checked = item.rule.isEffectivelyEnabled(), onCheckedChange = onToggle)
        }
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            IconButton(onClick = onMoveUp, enabled = canMoveUp) {
                Icon(Icons.Filled.ArrowUpward, contentDescription = stringResource(R.string.rules_cd_move_up))
            }
            IconButton(onClick = onMoveDown, enabled = canMoveDown) {
                Icon(Icons.Filled.ArrowDownward, contentDescription = stringResource(R.string.rules_cd_move_down))
            }
            IconButton(onClick = onEdit) {
                Icon(Icons.Filled.Edit, contentDescription = stringResource(R.string.rules_cd_edit))
            }
            IconButton(onClick = onDelete) {
                Icon(Icons.Filled.Delete, contentDescription = stringResource(R.string.rules_cd_delete))
            }
        }
    }
}

@Composable
private fun BuiltinRulesetsCard(
    recordMap: Map<String, RulesetRecord>,
    isSyncing: Boolean,
    onSyncAll: () -> Unit,
) {
    val baselineLabel = stringResource(R.string.rules_builtin_baseline)
    val notSyncedLabel = stringResource(R.string.rules_not_synced)
    SectionCard(
        title = stringResource(R.string.rules_builtin_title),
        trailing = {
            OutlinedButton(onClick = onSyncAll, enabled = !isSyncing) {
                if (isSyncing) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                } else {
                    Icon(Icons.Filled.Refresh, contentDescription = null, modifier = Modifier.size(16.dp))
                }
                Text(" ${stringResource(R.string.rules_sync_all)}")
            }
        },
    ) {
        TsubasaConstants.BUILTIN_RULESET_TAGS.forEach { tag ->
            val rec = recordMap[tag]
            val detail =
                if (rec != null && rec.size > 0L) {
                    val updated = formatRulesetUpdatedAt(rec.updatedAt).ifBlank { baselineLabel }
                    "${TrafficFormatter.formatBytes(rec.size)} · $updated"
                } else {
                    notSyncedLabel
                }
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = tag,
                    style = MaterialTheme.typography.bodyMedium,
                    fontWeight = FontWeight.Medium,
                    maxLines = 1,
                )
                Text(
                    text = detail,
                    style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    textAlign = TextAlign.End,
                    modifier = Modifier.weight(1f),
                )
            }
        }
    }
}

@Composable
private fun CustomRuleSetCard(
    ruleSet: AppCustomRuleSet,
    record: RulesetRecord?,
    isSyncing: Boolean,
    onSync: () -> Unit,
    onEdit: () -> Unit,
    onDelete: () -> Unit,
) {
    SectionCard(
        title = ruleSet.tag,
        trailing = {
            Row {
                IconButton(onClick = onSync, enabled = !isSyncing) {
                    Icon(
                        Icons.Filled.Refresh,
                        contentDescription = stringResource(R.string.rules_cd_sync_set, ruleSet.tag),
                    )
                }
                IconButton(onClick = onEdit) {
                    Icon(
                        Icons.Filled.Edit,
                        contentDescription = stringResource(R.string.rules_cd_edit_set, ruleSet.tag),
                    )
                }
                IconButton(onClick = onDelete) {
                    Icon(
                        Icons.Filled.Delete,
                        contentDescription = stringResource(R.string.rules_cd_delete_set, ruleSet.tag),
                    )
                }
            }
        },
    ) {
        val actionText =
            if (ruleSet.reject) {
                stringResource(R.string.rules_action_block)
            } else {
                ruleSet.outbound.orEmpty().ifBlank { TsubasaConstants.GROUP_DEFAULT }
            }
        val stateText =
            stringResource(if (ruleSet.isEffectivelyEnabled()) R.string.status_enabled else R.string.status_disabled)
        Text(
            text = stringResource(R.string.rules_set_meta, ruleSet.format ?: "binary", actionText, stateText),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        record?.let { rec ->
            val updated = formatRulesetUpdatedAt(rec.updatedAt).ifBlank { "-" }
            Text(
                text =
                    stringResource(
                        R.string.rules_set_size_updated,
                        TrafficFormatter.formatBytes(rec.size),
                        updated,
                    ),
                style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            rec.lastError?.takeIf { it.isNotBlank() }?.let { err ->
                Text(
                    text = stringResource(R.string.rules_set_error, err),
                    style = MaterialTheme.typography.labelSmall,
                    color = MaterialTheme.colorScheme.error,
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun UserRuleEditorDialog(
    initial: StoredUserRule?,
    onDismiss: () -> Unit,
    onSave: (StoredUserRule) -> Unit,
) {
    var kind by remember { mutableStateOf(normalizeRuleKind(initial?.rule?.kind)) }
    var pattern by remember { mutableStateOf(initial?.rule?.pattern.orEmpty()) }
    var outbound by remember { mutableStateOf(initial?.rule?.outbound ?: TsubasaConstants.GROUP_DEFAULT) }
    var reject by remember { mutableStateOf(initial?.rule?.reject ?: false) }
    var note by remember { mutableStateOf(initial?.note.orEmpty()) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                stringResource(
                    if (initial == null) R.string.rules_editor_new_title else R.string.rules_editor_edit_title,
                ),
            )
        },
        text = {
            UserRuleEditorFields(
                kind = kind,
                pattern = pattern,
                outbound = outbound,
                reject = reject,
                note = note,
                onKindChange = { kind = it },
                onPatternChange = { pattern = it },
                onOutboundChange = { outbound = it },
                onRejectChange = { reject = it },
                onNoteChange = { note = it },
            )
        },
        confirmButton = {
            TextButton(
                enabled = pattern.isNotBlank(),
                onClick = { onSave(buildStoredUserRule(initial, kind, pattern, outbound, reject, note)) },
            ) { Text(stringResource(R.string.action_save)) }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.action_cancel)) } },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun UserRuleEditorFields(
    kind: String,
    pattern: String,
    outbound: String,
    reject: Boolean,
    note: String,
    onKindChange: (String) -> Unit,
    onPatternChange: (String) -> Unit,
    onOutboundChange: (String) -> Unit,
    onRejectChange: (Boolean) -> Unit,
    onNoteChange: (String) -> Unit,
) {
    val kinds =
        listOf(
            "DOMAIN-SUFFIX" to stringResource(R.string.rules_kind_suffix),
            "DOMAIN" to stringResource(R.string.rules_kind_domain),
            "DOMAIN-KEYWORD" to stringResource(R.string.rules_kind_keyword),
            "IP-CIDR" to stringResource(R.string.rules_kind_cidr),
        )
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            kinds.forEachIndexed { idx, (key, label) ->
                SegmentedButton(
                    selected = kind == key,
                    onClick = { onKindChange(key) },
                    shape = SegmentedButtonDefaults.itemShape(idx, kinds.size),
                ) { Text(label) }
            }
        }
        OutlinedTextField(
            value = pattern,
            onValueChange = onPatternChange,
            label = { Text(stringResource(R.string.rules_pattern_label)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(stringResource(R.string.rules_reject_switch), style = MaterialTheme.typography.bodyMedium)
            Switch(checked = reject, onCheckedChange = onRejectChange)
        }
        if (!reject) {
            OutlinedTextField(
                value = outbound,
                onValueChange = onOutboundChange,
                label = { Text(stringResource(R.string.rules_outbound_label)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        }
        OutlinedTextField(
            value = note,
            onValueChange = onNoteChange,
            label = { Text(stringResource(R.string.rules_note_label)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

internal fun formatRulesetUpdatedAt(
    raw: String,
    zoneId: ZoneId = ZoneId.systemDefault(),
): String {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return ""
    return try {
        val instant = Instant.parse(trimmed)
        DateTimeFormatter
            .ofPattern("yyyy-MM-dd HH:mm", Locale.ROOT)
            .withZone(zoneId)
            .format(instant)
    } catch (_: Exception) {
        trimmed
    }
}

private fun normalizeRuleKind(raw: String?): String =
    when (raw?.trim()?.uppercase(Locale.ROOT)) {
        null, "", "DOMAIN_SUFFIX", "DOMAIN-SUFFIX" -> "DOMAIN-SUFFIX"
        "DOMAIN" -> "DOMAIN"
        "DOMAIN_KEYWORD", "DOMAIN-KEYWORD" -> "DOMAIN-KEYWORD"
        "DOMAIN_REGEX", "DOMAIN-REGEX" -> "DOMAIN-REGEX"
        "IP_CIDR", "IP-CIDR" -> "IP-CIDR"
        else -> "DOMAIN-SUFFIX"
    }

private fun buildStoredUserRule(
    initial: StoredUserRule?,
    kind: String,
    pattern: String,
    outbound: String,
    reject: Boolean,
    note: String,
): StoredUserRule {
    val clean = pattern.trim()
    val resolvedOutbound = if (reject) null else outbound.trim().ifEmpty { TsubasaConstants.GROUP_DEFAULT }
    val rule =
        AppUserRule(
            kind = normalizeRuleKind(kind),
            pattern = clean,
            outbound = resolvedOutbound,
            reject = reject,
            enabled = initial?.rule?.enabled ?: true,
        )
    return StoredUserRule(
        id = initial?.id ?: UUID.randomUUID().toString(),
        rule = rule,
        note = note.trim(),
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CustomRuleSetEditorDialog(
    initial: AppCustomRuleSet?,
    onDismiss: () -> Unit,
    onSave: (AppCustomRuleSet, String?) -> Unit,
) {
    var tag by remember { mutableStateOf(initial?.tag.orEmpty()) }
    var url by remember { mutableStateOf(initial?.url.orEmpty()) }
    var format by remember { mutableStateOf(initial?.format ?: "binary") }
    var outbound by remember { mutableStateOf(initial?.outbound ?: TsubasaConstants.GROUP_DEFAULT) }
    var reject by remember { mutableStateOf(initial?.reject ?: false) }
    var enabled by remember { mutableStateOf(initial?.isEffectivelyEnabled() ?: true) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = {
            Text(
                stringResource(
                    if (initial == null) R.string.rules_set_editor_new_title else R.string.rules_set_editor_edit_title,
                ),
            )
        },
        text = {
            CustomRuleSetEditorFields(
                tag = tag,
                url = url,
                format = format,
                outbound = outbound,
                reject = reject,
                enabled = enabled,
                onTagChange = { tag = it },
                onUrlChange = { url = it },
                onFormatChange = { format = it },
                onOutboundChange = { outbound = it },
                onRejectChange = { reject = it },
                onEnabledChange = { enabled = it },
            )
        },
        confirmButton = {
            TextButton(
                enabled = tag.isNotBlank() && url.isNotBlank(),
                onClick = {
                    val resolvedOutbound =
                        if (reject) null else outbound.trim().ifEmpty { TsubasaConstants.GROUP_DEFAULT }
                    onSave(
                        AppCustomRuleSet(tag.trim(), url.trim(), format, resolvedOutbound, reject, enabled),
                        initial?.tag,
                    )
                },
            ) { Text(stringResource(R.string.action_save)) }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text(stringResource(R.string.action_cancel)) } },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CustomRuleSetEditorFields(
    tag: String,
    url: String,
    format: String,
    outbound: String,
    reject: Boolean,
    enabled: Boolean,
    onTagChange: (String) -> Unit,
    onUrlChange: (String) -> Unit,
    onFormatChange: (String) -> Unit,
    onOutboundChange: (String) -> Unit,
    onRejectChange: (Boolean) -> Unit,
    onEnabledChange: (Boolean) -> Unit,
) {
    val formatChoices =
        listOf(
            "binary" to stringResource(R.string.rules_set_format_binary),
            "source" to stringResource(R.string.rules_set_format_source),
        )
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        OutlinedTextField(
            value = tag,
            onValueChange = onTagChange,
            label = { Text(stringResource(R.string.rules_set_tag_label)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = url,
            onValueChange = onUrlChange,
            label = { Text(stringResource(R.string.rules_set_url_label)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            formatChoices.forEachIndexed { idx, (key, label) ->
                SegmentedButton(
                    selected = format == key,
                    onClick = { onFormatChange(key) },
                    shape = SegmentedButtonDefaults.itemShape(idx, 2),
                ) { Text(label) }
            }
        }
        RuleSetSwitchRow(
            label = stringResource(R.string.rules_set_reject_switch),
            checked = reject,
            onCheckedChange = onRejectChange,
        )
        if (!reject) {
            OutlinedTextField(
                value = outbound,
                onValueChange = onOutboundChange,
                label = { Text(stringResource(R.string.rules_set_outbound_label)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        }
        RuleSetSwitchRow(
            label = stringResource(R.string.rules_set_enable_switch),
            checked = enabled,
            onCheckedChange = onEnabledChange,
        )
    }
}

@Composable
private fun RuleSetSwitchRow(
    label: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(label, style = MaterialTheme.typography.bodyMedium)
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}
