package io.github.shiyang1026.tsubasax.ui.nodes

import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.model.AppCustomGroup
import io.github.shiyang1026.tsubasax.model.SubscriptionProfile
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun SubscriptionEditorDialog(
    initial: SubscriptionProfile?,
    onDismiss: () -> Unit,
    onSave: (name: String, url: String, cadence: String, enabled: Boolean, id: String?) -> Unit,
) {
    var name by remember { mutableStateOf(initial?.name.orEmpty()) }
    var url by remember { mutableStateOf(initial?.url.orEmpty()) }
    var cadence by remember { mutableStateOf(initial?.cadence ?: "daily") }
    var enabled by remember { mutableStateOf(initial?.enabled ?: true) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (initial == null) "新增订阅" else "编辑订阅") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                OutlinedTextField(
                    value = name,
                    onValueChange = { name = it },
                    label = { Text("订阅名称") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = url,
                    onValueChange = { url = it },
                    label = { Text("订阅地址（HTTPS）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                val cadences = listOf("manual" to "手动", "daily" to "每日", "weekly" to "每周")
                SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
                    cadences.forEachIndexed { idx, (key, label) ->
                        SegmentedButton(
                            selected = cadence == key,
                            onClick = { cadence = key },
                            shape = SegmentedButtonDefaults.itemShape(idx, cadences.size),
                        ) {
                            Text(label)
                        }
                    }
                }
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text("启用该订阅", style = MaterialTheme.typography.bodyMedium)
                    Switch(checked = enabled, onCheckedChange = { enabled = it })
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = name.isNotBlank() && url.isNotBlank(),
                onClick = { onSave(name, url, cadence, enabled, initial?.id) },
            ) {
                Text("保存")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("取消")
            }
        },
    )
}

@Composable
fun CustomGroupEditorDialog(
    initial: AppCustomGroup?,
    availableOutbounds: List<String>,
    onDismiss: () -> Unit,
    onSave: (AppCustomGroup, String?) -> Unit,
) {
    var tag by remember { mutableStateOf(initial?.tag.orEmpty()) }
    var type by remember { mutableStateOf(initial?.type ?: "selector") }
    var selectedOutbounds by remember { mutableStateOf(initial?.outbounds?.toSet().orEmpty()) }
    var url by remember { mutableStateOf(initial?.url.orEmpty()) }
    var tolerance by remember {
        mutableStateOf(
            initial
                ?.tolerance
                ?.takeIf { it > 0 }
                ?.toString()
                .orEmpty(),
        )
    }
    var interruptExisting by remember { mutableStateOf(initial?.interruptExistConnections ?: false) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (initial == null) "新建自定义策略组" else "编辑策略组") },
        text = {
            Column(
                modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
            ) {
                CustomGroupFormFields(
                    tag = tag,
                    type = type,
                    url = url,
                    tolerance = tolerance,
                    interruptExisting = interruptExisting,
                    onTagChange = { tag = it },
                    onTypeChange = { type = it },
                    onUrlChange = { url = it },
                    onToleranceChange = { tolerance = it },
                    onInterruptChange = { interruptExisting = it },
                )
                CustomGroupMemberPicker(
                    availableOutbounds = availableOutbounds,
                    selectedOutbounds = selectedOutbounds,
                    onToggle = { outbound ->
                        selectedOutbounds =
                            if (outbound in selectedOutbounds) {
                                selectedOutbounds - outbound
                            } else {
                                selectedOutbounds + outbound
                            }
                    },
                )
            }
        },
        confirmButton = {
            TextButton(
                enabled = tag.isNotBlank() && selectedOutbounds.isNotEmpty(),
                onClick = {
                    val ordered = availableOutbounds.filter { it in selectedOutbounds }
                    val built =
                        AppCustomGroup(
                            tag = tag.trim(),
                            type = type,
                            outbounds = ordered,
                            default = ordered.firstOrNull(),
                            url = url.trim().ifEmpty { null },
                            tolerance = tolerance.trim().toIntOrNull() ?: 0,
                            interruptExistConnections = interruptExisting,
                        )
                    onSave(built, initial?.tag)
                },
            ) {
                Text("保存")
            }
        },
        dismissButton = { TextButton(onClick = onDismiss) { Text("取消") } },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun CustomGroupFormFields(
    tag: String,
    type: String,
    url: String,
    tolerance: String,
    interruptExisting: Boolean,
    onTagChange: (String) -> Unit,
    onTypeChange: (String) -> Unit,
    onUrlChange: (String) -> Unit,
    onToleranceChange: (String) -> Unit,
    onInterruptChange: (Boolean) -> Unit,
) {
    OutlinedTextField(
        value = tag,
        onValueChange = onTagChange,
        label = { Text("策略组名称") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    val types = listOf("selector" to "手动", "urltest" to "测速", "fallback" to "容灾", "loadbalance" to "均衡")
    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        types.forEachIndexed { idx, (key, label) ->
            SegmentedButton(
                selected = type == key,
                onClick = { onTypeChange(key) },
                shape = SegmentedButtonDefaults.itemShape(idx, types.size),
            ) {
                Text(label)
            }
        }
    }
    if (type != "selector") {
        OutlinedTextField(
            value = url,
            onValueChange = onUrlChange,
            label = { Text("测速 URL（可选）") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = tolerance,
            onValueChange = onToleranceChange,
            label = { Text("切换容差 ms（可选）") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
    }
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text("切换时中断存量连接", style = MaterialTheme.typography.bodyMedium)
        Switch(checked = interruptExisting, onCheckedChange = onInterruptChange)
    }
}

@Composable
private fun CustomGroupMemberPicker(
    availableOutbounds: List<String>,
    selectedOutbounds: Set<String>,
    onToggle: (String) -> Unit,
) {
    Text("选择成员出口（至少 1 项）", style = MaterialTheme.typography.labelLarge)
    availableOutbounds.forEach { outbound ->
        Row(
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable { onToggle(outbound) },
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Checkbox(checked = outbound in selectedOutbounds, onCheckedChange = null)
            Text(outbound, style = MaterialTheme.typography.bodyMedium)
        }
    }
}
