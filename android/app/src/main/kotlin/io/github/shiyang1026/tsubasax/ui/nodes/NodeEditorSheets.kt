package io.github.shiyang1026.tsubasax.ui.nodes

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.verticalScroll
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Checkbox
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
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
import androidx.compose.ui.text.input.PasswordVisualTransformation
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.AppProtocolOptions
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import java.util.Locale

private data class NodeFormDraft(
    val name: String = "",
    val server: String = "",
    val tcpServer: String = "",
    val password: String = "",
    val viaPassword: String = "",
    val transport: String = "udp",
    val obfs: Boolean = false,
    val obfsPrefix: String = "",
    val sni: String = "",
    val pin: String = "",
    val look: String = "",
    val hello: String = "",
    val ip: String = "",
    val alsoText: String = "",
) {
    fun toNodeInput(
        initial: AppNodeInput?,
        protocol: AppProtocolOptions?,
    ): AppNodeInput {
        val alsoList = alsoText.split(',').map { it.trim() }.filter { it.isNotEmpty() }
        val passwordChanged = initial?.password.orEmpty().trim() != password.trim()
        val viaChanged = initial?.viaPassword.orEmpty().trim() != viaPassword.trim()
        val cleanLook = look.trim().lowercase(Locale.ROOT).ifEmpty { null }
        val normalizedPrefix =
            if (obfs) {
                when (obfsPrefix.trim().lowercase(Locale.ROOT)) {
                    "none" -> "none"
                    "tls" -> "tls"
                    else -> null
                }
            } else {
                null
            }
        val normalizedHello =
            if (cleanLook != null && hello.trim().lowercase(Locale.ROOT) == "browser") {
                "browser"
            } else {
                null
            }
        return AppNodeInput(
            name = name.trim(),
            server = server.trim(),
            tcpServer = tcpServer.trim().ifEmpty { null },
            password = password.trim().ifEmpty { null },
            psk = if (passwordChanged) null else initial?.psk,
            viaPassword = viaPassword.trim().ifEmpty { null },
            viaPsk = if (viaChanged) null else initial?.viaPsk,
            transport = transport,
            obfs = obfs,
            obfsPrefix = normalizedPrefix,
            sni = sni.trim().ifEmpty { null },
            pin = pin.trim().ifEmpty { null },
            look = cleanLook,
            hello = normalizedHello,
            ip = ip.trim().ifEmpty { null },
            also = alsoList,
            protocol = protocol,
            enabled = initial?.enabled ?: true,
        )
    }

    companion object {
        fun fromNode(initial: AppNodeInput?): NodeFormDraft =
            NodeFormDraft(
                name = initial?.name.orEmpty(),
                server = initial?.server.orEmpty(),
                tcpServer = initial?.tcpServer.orEmpty(),
                password = initial?.password.orEmpty(),
                viaPassword = initial?.viaPassword.orEmpty(),
                transport = initial?.transport?.ifBlank { "udp" } ?: "udp",
                obfs = initial?.obfs ?: false,
                obfsPrefix =
                    when (initial?.obfsPrefix?.trim()?.lowercase(Locale.ROOT)) {
                        "none" -> "none"
                        "tls" -> "tls"
                        else -> ""
                    },
                sni = initial?.sni.orEmpty(),
                pin = initial?.pin.orEmpty(),
                look = initial?.look.orEmpty(),
                hello =
                    if (initial?.hello?.trim()?.lowercase(Locale.ROOT) == "browser") {
                        "browser"
                    } else {
                        ""
                    },
                ip = initial?.ip.orEmpty(),
                alsoText = initial?.also?.joinToString(", ").orEmpty(),
            )
    }
}

@Composable
fun NodeEditorDialog(
    initial: AppNodeInput?,
    onDismiss: () -> Unit,
    onSave: (AppNodeInput, String?) -> Unit,
) {
    var draft by remember { mutableStateOf(NodeFormDraft.fromNode(initial)) }
    var showAdvanced by remember { mutableStateOf(initial?.protocol != null) }
    var protocolDraft by remember { mutableStateOf(ProtocolDraft.fromOptions(initial?.protocol)) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(if (initial == null) "新增节点" else "编辑节点") },
        text = {
            Column(
                modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
                verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
            ) {
                NodeBasicFields(draft = draft, onDraftChange = { draft = it })
                NodeObfsAndTlsFields(draft = draft, onDraftChange = { draft = it })
                Row(
                    modifier =
                        Modifier
                            .fillMaxWidth()
                            .heightIn(min = 48.dp)
                            .clickable { showAdvanced = !showAdvanced },
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.SpaceBetween,
                ) {
                    Text("高级协议参数（单节点覆盖）", style = MaterialTheme.typography.titleSmall)
                    Icon(
                        imageVector = if (showAdvanced) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
                        contentDescription = null,
                    )
                }
                AnimatedVisibility(visible = showAdvanced) {
                    ProtocolOptionsEditorFields(draft = protocolDraft, onDraftChange = { protocolDraft = it })
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = draft.name.isNotBlank() && draft.server.isNotBlank(),
                onClick = {
                    val built =
                        draft.toNodeInput(
                            initial = initial,
                            protocol = if (showAdvanced) protocolDraft.toOptionsOrNull() else null,
                        )
                    onSave(built, initial?.name)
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
private fun NodeBasicFields(
    draft: NodeFormDraft,
    onDraftChange: (NodeFormDraft) -> Unit,
) {
    OutlinedTextField(
        value = draft.name,
        onValueChange = { onDraftChange(draft.copy(name = it)) },
        label = { Text("节点名称") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = draft.server,
        onValueChange = { onDraftChange(draft.copy(server = it)) },
        label = { Text("服务器地址（host:port）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = draft.tcpServer,
        onValueChange = { onDraftChange(draft.copy(tcpServer = it)) },
        label = { Text("TCP 备用地址（可选）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = draft.password,
        onValueChange = { onDraftChange(draft.copy(password = it)) },
        label = { Text("密码") },
        singleLine = true,
        visualTransformation = PasswordVisualTransformation(),
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = draft.viaPassword,
        onValueChange = { onDraftChange(draft.copy(viaPassword = it)) },
        label = { Text("中继密码 via（可选）") },
        singleLine = true,
        visualTransformation = PasswordVisualTransformation(),
        modifier = Modifier.fillMaxWidth(),
    )
    val transports = listOf("udp" to "UDP", "auto" to "自动回退", "tcp" to "TCP (AnyTLS)")
    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        transports.forEachIndexed { idx, (key, label) ->
            SegmentedButton(
                selected = draft.transport == key,
                onClick = { onDraftChange(draft.copy(transport = key)) },
                shape = SegmentedButtonDefaults.itemShape(idx, transports.size),
            ) {
                Text(label)
            }
        }
    }
}

@Composable
private fun NodeObfsAndTlsFields(
    draft: NodeFormDraft,
    onDraftChange: (NodeFormDraft) -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text("启用混淆（obfs）", style = MaterialTheme.typography.bodyMedium)
        Switch(checked = draft.obfs, onCheckedChange = { onDraftChange(draft.copy(obfs = it)) })
    }
    if (draft.obfs) {
        ObfsPrefixSelector(draft = draft, onDraftChange = onDraftChange)
    }
    OutlinedTextField(
        value = draft.sni,
        onValueChange = { onDraftChange(draft.copy(sni = it)) },
        label = { Text("SNI（可选）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = draft.look,
        onValueChange = { onDraftChange(draft.copy(look = it)) },
        label = { Text("伪装特征 look（可选）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    HelloModeSelector(draft = draft, onDraftChange = onDraftChange)
    OutlinedTextField(
        value = draft.ip,
        onValueChange = { onDraftChange(draft.copy(ip = it)) },
        label = { Text("隧道内网段 ip（可选，如 10.9.0.5/24）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = draft.pin,
        onValueChange = { onDraftChange(draft.copy(pin = it)) },
        label = { Text("证书指纹 pin（可选）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = draft.alsoText,
        onValueChange = { onDraftChange(draft.copy(alsoText = it)) },
        label = { Text("附加路径 also（逗号分隔，可选）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun ObfsPrefixSelector(
    draft: NodeFormDraft,
    onDraftChange: (NodeFormDraft) -> Unit,
) {
    val prefixes = listOf("" to "自动", "none" to "无前缀", "tls" to "TLS")
    Text("混淆前缀（obfs_prefix）", style = MaterialTheme.typography.labelMedium)
    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        prefixes.forEachIndexed { idx, (key, label) ->
            SegmentedButton(
                selected = draft.obfsPrefix == key,
                onClick = { onDraftChange(draft.copy(obfsPrefix = key)) },
                shape = SegmentedButtonDefaults.itemShape(idx, prefixes.size),
            ) {
                Text(label)
            }
        }
    }
    val warnTlsOnUdp = draft.obfsPrefix == "tls" && draft.transport != "faketcp"
    Text(
        text =
            if (warnTlsOnUdp) {
                "警告：UDP 路径手动指定 tls 前缀会暴露固定 TLS 记录头特征，建议改为自动。"
            } else {
                "默认自动：UDP 无前缀，FakeTCP 自动附加 TLS 头。"
            },
        style = MaterialTheme.typography.bodySmall,
        color =
            if (warnTlsOnUdp) {
                MaterialTheme.colorScheme.error
            } else {
                MaterialTheme.colorScheme.onSurfaceVariant
            },
    )
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun HelloModeSelector(
    draft: NodeFormDraft,
    onDraftChange: (NodeFormDraft) -> Unit,
) {
    val helloModes = listOf("" to "默认", "browser" to "浏览器 (browser)")
    Text("握手模拟（hello）", style = MaterialTheme.typography.labelMedium)
    SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
        helloModes.forEachIndexed { idx, (key, label) ->
            SegmentedButton(
                selected = draft.hello == key,
                onClick = { onDraftChange(draft.copy(hello = key)) },
                shape = SegmentedButtonDefaults.itemShape(idx, helloModes.size),
            ) {
                Text(label)
            }
        }
    }
    Text(
        text = "配合 look 伪装与 v313+ 服务端启用浏览器握手模拟，未启用 look 时自动忽略。",
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
}

data class ProtocolDraft(
    val paths: String = "",
    val hop: String = "",
    val fec: Boolean? = null,
    val fecMinRedundancy: String = "",
    val fecResidualTarget: String = "",
    val harq: Boolean? = null,
    val noTailRepair: Boolean? = null,
    val autotune: String = "",
    val udpOverStream: Boolean? = null,
    val maxRate: String = "",
    val connWindow: String = "",
    val mtu: String = "",
    val fallbackTimeout: String = "",
    val http3Downgrade: Boolean? = null,
    val rests: Boolean? = null,
) {
    fun toOptionsOrNull(): AppProtocolOptions? {
        val opts =
            AppProtocolOptions(
                paths = paths.trim().toIntOrNull(),
                hop = hop.trim().ifEmpty { null },
                fec = fec,
                fecMinRedundancy = fecMinRedundancy.trim().toIntOrNull(),
                fecResidualTarget = fecResidualTarget.trim().toDoubleOrNull(),
                harq = harq,
                noTailRepair = noTailRepair,
                autotune = autotune.trim().ifEmpty { null },
                udpOverStream = udpOverStream,
                maxRate = maxRate.trim().ifEmpty { null },
                connWindow = connWindow.trim().toLongOrNull(),
                mtu = mtu.trim().toIntOrNull(),
                http3Downgrade = http3Downgrade,
                rests = rests,
                fallbackTimeout = fallbackTimeout.trim().ifEmpty { null },
            )
        return if (opts == AppProtocolOptions()) null else opts
    }

    companion object {
        fun fromOptions(opts: AppProtocolOptions?): ProtocolDraft =
            if (opts == null) {
                ProtocolDraft()
            } else {
                ProtocolDraft(
                    paths = opts.paths?.toString().orEmpty(),
                    hop = opts.hop.orEmpty(),
                    fec = opts.fec,
                    fecMinRedundancy = opts.fecMinRedundancy?.toString().orEmpty(),
                    fecResidualTarget = opts.fecResidualTarget?.toString().orEmpty(),
                    harq = opts.harq,
                    noTailRepair = opts.noTailRepair,
                    autotune = opts.autotune.orEmpty(),
                    udpOverStream = opts.udpOverStream,
                    maxRate = opts.maxRate.orEmpty(),
                    connWindow = opts.connWindow?.toString().orEmpty(),
                    mtu = opts.mtu?.toString().orEmpty(),
                    fallbackTimeout = opts.fallbackTimeout.orEmpty(),
                    http3Downgrade = opts.http3Downgrade,
                    rests = opts.rests,
                )
            }
    }
}

@Composable
fun ProtocolOptionsEditorFields(
    draft: ProtocolDraft,
    onDraftChange: (ProtocolDraft) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        OutlinedTextField(
            value = draft.paths,
            onValueChange = { onDraftChange(draft.copy(paths = it)) },
            label = { Text("并行路径数 paths（整数）") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = draft.hop,
            onValueChange = { onDraftChange(draft.copy(hop = it)) },
            label = { Text("中继跳配置 hop") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        ProtocolFecAndAutotuneFields(draft = draft, onDraftChange = onDraftChange)
        TriStateToggleRow("UDP over Stream", draft.udpOverStream) {
            onDraftChange(draft.copy(udpOverStream = it))
        }
        OutlinedTextField(
            value = draft.maxRate,
            onValueChange = { onDraftChange(draft.copy(maxRate = it)) },
            label = { Text("最大速率限制 max_rate（如 200Mbps）") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = draft.connWindow,
            onValueChange = { onDraftChange(draft.copy(connWindow = it)) },
            label = { Text("连接窗口 conn_window") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = draft.mtu,
            onValueChange = { onDraftChange(draft.copy(mtu = it)) },
            label = { Text("协议 MTU（如 1280）") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        OutlinedTextField(
            value = draft.fallbackTimeout,
            onValueChange = { onDraftChange(draft.copy(fallbackTimeout = it)) },
            label = { Text("回退超时 fallback_timeout（如 3s）") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        TriStateToggleRow("HTTP/3 降级 http3_downgrade", draft.http3Downgrade) {
            onDraftChange(draft.copy(http3Downgrade = it))
        }
        TriStateToggleRow("静默休眠 rests", draft.rests) { onDraftChange(draft.copy(rests = it)) }
    }
}

@Composable
private fun ProtocolFecAndAutotuneFields(
    draft: ProtocolDraft,
    onDraftChange: (ProtocolDraft) -> Unit,
) {
    Text(
        text =
            "传统 FEC / HARQ 参数（fec_max_gen、fec_min_redundancy、" +
                "fec_residual_target、harq）仅适用于 <= v312 服务端；" +
                "v313+ 自动启用流式内联 FEC。",
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.onSurfaceVariant,
    )
    TriStateToggleRow("前向纠错 fec", draft.fec) { onDraftChange(draft.copy(fec = it)) }
    OutlinedTextField(
        value = draft.fecMinRedundancy,
        onValueChange = { onDraftChange(draft.copy(fecMinRedundancy = it)) },
        label = { Text("FEC 最小冗余 fec_min_redundancy") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    OutlinedTextField(
        value = draft.fecResidualTarget,
        onValueChange = { onDraftChange(draft.copy(fecResidualTarget = it)) },
        label = { Text("FEC 残余丢包目标 fec_residual_target") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
    TriStateToggleRow("混合重传 harq", draft.harq) { onDraftChange(draft.copy(harq = it)) }
    TriStateToggleRow("禁用尾包修复 no_tail_repair", draft.noTailRepair) {
        onDraftChange(draft.copy(noTailRepair = it))
    }
    OutlinedTextField(
        value = draft.autotune,
        onValueChange = { onDraftChange(draft.copy(autotune = it)) },
        label = { Text("混淆前缀寻优 autotune（如 30m，仅混淆模式生效）") },
        singleLine = true,
        modifier = Modifier.fillMaxWidth(),
    )
}

@Composable
private fun TriStateToggleRow(
    label: String,
    value: Boolean?,
    onChange: (Boolean?) -> Unit,
) {
    val stateLabel =
        when (value) {
            null -> "默认"
            true -> "开启"
            false -> "关闭"
        }
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .heightIn(min = 48.dp)
                .clickable {
                    val next =
                        when (value) {
                            null -> true
                            true -> false
                            false -> null
                        }
                    onChange(next)
                },
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(text = label, style = MaterialTheme.typography.bodyMedium)
        Row(verticalAlignment = Alignment.CenterVertically) {
            Text(
                text = stateLabel,
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.primary,
            )
            Checkbox(
                checked = value == true,
                onCheckedChange = { checked -> onChange(if (checked) true else false) },
            )
        }
    }
}

@Composable
fun BulkImportDialog(
    onDismiss: () -> Unit,
    onImport: (String) -> Unit,
    onScanQr: () -> Unit,
) {
    var rawText by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("批量导入节点") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                Text(
                    text = "粘贴一条或多条 tsubasa:// 链接，或 Base64 编码的订阅内容。",
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                OutlinedTextField(
                    value = rawText,
                    onValueChange = { rawText = it },
                    modifier = Modifier.fillMaxWidth(),
                    minLines = 4,
                    maxLines = 8,
                    placeholder = { Text("tsubasa://...") },
                )
                OutlinedButton(
                    onClick = onScanQr,
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text("改为扫描二维码")
                }
            }
        },
        confirmButton = {
            TextButton(
                enabled = rawText.isNotBlank(),
                onClick = { onImport(rawText) },
            ) {
                Text("导入")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("取消")
            }
        },
    )
}
