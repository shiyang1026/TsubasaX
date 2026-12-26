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
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.text.style.TextAlign
import androidx.compose.ui.unit.dp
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
                title = { Text("规则与规则集") },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回设置")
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

    if (showCreateRule || editingRule != null) {
        UserRuleEditorDialog(
            initial = editingRule,
            onDismiss = {
                showCreateRule = false
                editingRule = null
            },
            onSave = { saved ->
                actions.saveUserRule(saved)
                showCreateRule = false
                editingRule = null
            },
        )
    }
    if (showCreateRuleSet || editingRuleSet != null) {
        CustomRuleSetEditorDialog(
            initial = editingRuleSet,
            onDismiss = {
                showCreateRuleSet = false
                editingRuleSet = null
            },
            onSave = { rs, origTag ->
                actions.saveCustomRuleSet(rs, origTag)
                showCreateRuleSet = false
                editingRuleSet = null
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
            SectionActionHeader("自定义规则（${uiState.config.userRules.size}）", " 新增规则", onCreateRule)
        }
        if (uiState.config.userRules.isEmpty()) {
            item(key = "user_rules_empty") {
                EmptyStateCard("暂无自定义规则", "自定义规则按从上到下优先级匹配，可覆盖内置分流。")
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
        item(key = "custom_rulesets_header") {
            SectionActionHeader("自定义远程规则集（${uiState.config.customRuleSets.size}）", " 新增规则集", onCreateRuleSet)
        }
        if (uiState.config.customRuleSets.isEmpty()) {
            item(key = "custom_rulesets_empty") {
                EmptyStateCard("暂无自定义规则集", "支持添加 .srs 二进制或 JSON 规则集 URL 并统一受 32 MiB 配额保护。")
            }
        } else {
            itemsIndexed(uiState.config.customRuleSets, key = { _, rs -> rs.tag }) { _, rs ->
                CustomRuleSetCard(
                    ruleSet = rs,
                    record = recordMap[rs.tag],
                    isSyncing = uiState.isSyncingRulesets,
                    onSync = { actions.syncRulesets(listOf(rs.tag)) },
                    onEdit = { onEditRuleSet(rs) },
                    onDelete = { actions.deleteCustomRuleSet(rs.tag) },
                )
            }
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
            "拦截 (block)"
        } else {
            item.rule.outbound
                .orEmpty()
                .ifBlank { TsubasaConstants.GROUP_DEFAULT }
        }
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
                    text = "动作：$targetLabel" + if (item.note.isNotBlank()) " · ${item.note}" else "",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Switch(checked = item.rule.isEffectivelyEnabled(), onCheckedChange = onToggle)
        }
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            IconButton(onClick = onMoveUp, enabled = canMoveUp) {
                Icon(Icons.Filled.ArrowUpward, contentDescription = "提高优先级")
            }
            IconButton(onClick = onMoveDown, enabled = canMoveDown) {
                Icon(Icons.Filled.ArrowDownward, contentDescription = "降低优先级")
            }
            IconButton(onClick = onEdit) {
                Icon(Icons.Filled.Edit, contentDescription = "编辑规则")
            }
            IconButton(onClick = onDelete) {
                Icon(Icons.Filled.Delete, contentDescription = "删除规则")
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
    SectionCard(
        title = "内置规则集（.srs）",
        trailing = {
            OutlinedButton(onClick = onSyncAll, enabled = !isSyncing) {
                if (isSyncing) {
                    CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
                } else {
                    Icon(Icons.Filled.Refresh, contentDescription = null, modifier = Modifier.size(16.dp))
                }
                Text(" 一键更新")
            }
        },
    ) {
        TsubasaConstants.BUILTIN_RULESET_TAGS.forEach { tag ->
            val rec = recordMap[tag]
            val detail =
                if (rec != null && rec.size > 0L) {
                    val updated = formatRulesetUpdatedAt(rec.updatedAt).ifBlank { "内置基线" }
                    "${TrafficFormatter.formatBytes(rec.size)} · $updated"
                } else {
                    "尚未同步"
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
                    Icon(Icons.Filled.Refresh, contentDescription = "同步规则集 ${ruleSet.tag}")
                }
                IconButton(onClick = onEdit) {
                    Icon(Icons.Filled.Edit, contentDescription = "编辑规则集 ${ruleSet.tag}")
                }
                IconButton(onClick = onDelete) {
                    Icon(Icons.Filled.Delete, contentDescription = "删除规则集 ${ruleSet.tag}")
                }
            }
        },
    ) {
        val actionText =
            if (ruleSet.reject) {
                "拦截"
            } else {
                ruleSet.outbound.orEmpty().ifBlank { TsubasaConstants.GROUP_DEFAULT }
            }
        val stateText = if (ruleSet.isEffectivelyEnabled()) "已启用" else "已停用"
        Text(
            text = "格式 ${ruleSet.format ?: "binary"} · 动作 $actionText · $stateText",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        record?.let { rec ->
            val updated = formatRulesetUpdatedAt(rec.updatedAt).ifBlank { "-" }
            Text(
                text = "大小 ${TrafficFormatter.formatBytes(rec.size)} · 更新于 $updated",
                style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
            rec.lastError?.takeIf { it.isNotBlank() }?.let { err ->
                Text(
                    text = "错误：$err",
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
        title = { Text(if (initial == null) "新增自定义规则" else "编辑自定义规则") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                val kinds =
                    listOf(
                        "DOMAIN-SUFFIX" to "后缀",
                        "DOMAIN" to "域名",
                        "DOMAIN-KEYWORD" to "关键字",
                        "IP-CIDR" to "IP段",
                    )
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    kinds.forEachIndexed { idx, (key, label) ->
                        SegmentedButton(
                            selected = kind == key,
                            onClick = { kind = key },
                            shape = SegmentedButtonDefaults.itemShape(idx, kinds.size),
                        ) { Text(label) }
                    }
                }
                OutlinedTextField(
                    value = pattern,
                    onValueChange = { pattern = it },
                    label = { Text("匹配值（如 example.com 或 1.1.1.0/24）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text("直接拦截流量", style = MaterialTheme.typography.bodyMedium)
                    Switch(checked = reject, onCheckedChange = { reject = it })
                }
                if (!reject) {
                    OutlinedTextField(
                        value = outbound,
                        onValueChange = { outbound = it },
                        label = { Text("目标出口（默认出口 / direct / AI 专线）") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                OutlinedTextField(
                    value = note,
                    onValueChange = { note = it },
                    label = { Text("备注（可选）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                enabled = pattern.isNotBlank(),
                onClick = { onSave(buildStoredUserRule(initial, kind, pattern, outbound, reject, note)) },
            ) { Text("保存") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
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
            .ofPattern("yyyy-MM-dd HH:mm", Locale.US)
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
        title = { Text(if (initial == null) "新增远程规则集" else "编辑规则集") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                OutlinedTextField(
                    value = tag,
                    onValueChange = { tag = it },
                    label = { Text("规则集标识 tag") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = url,
                    onValueChange = { url = it },
                    label = { Text("远程地址 URL") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    listOf("binary" to ".srs 二进制", "source" to "JSON 源码").forEachIndexed { idx, (key, label) ->
                        SegmentedButton(
                            selected = format == key,
                            onClick = { format = key },
                            shape = SegmentedButtonDefaults.itemShape(idx, 2),
                        ) { Text(label) }
                    }
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text("命中后拦截", style = MaterialTheme.typography.bodyMedium)
                    Switch(checked = reject, onCheckedChange = { reject = it })
                }
                if (!reject) {
                    OutlinedTextField(
                        value = outbound,
                        onValueChange = { outbound = it },
                        label = { Text("目标出口") },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text("启用该规则集", style = MaterialTheme.typography.bodyMedium)
                    Switch(checked = enabled, onCheckedChange = { enabled = it })
                }
            }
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
            ) { Text("保存") }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}
