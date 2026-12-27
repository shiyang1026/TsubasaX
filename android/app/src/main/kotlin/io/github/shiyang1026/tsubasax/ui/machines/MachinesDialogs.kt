package io.github.shiyang1026.tsubasax.ui.machines

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.graphics.Bitmap
import android.os.Build
import androidx.compose.foundation.Image
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.QrCodeScanner
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.ListItem
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.RadioButton
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.Color
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.model.MeshCreateResponse
import io.github.shiyang1026.tsubasax.model.MeshPeerNode
import io.github.shiyang1026.tsubasax.model.MeshServiceThing
import io.github.shiyang1026.tsubasax.qr.QrCodeCodec
import io.github.shiyang1026.tsubasax.qr.QrScannerDialog
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXRadius
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.MeshShareCodeDisplay
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.Locale

@Composable
fun CreateNetworkDialog(
    onDismiss: () -> Unit,
    onCreate: (deviceName: String) -> Unit,
) {
    var deviceName by remember { mutableStateOf(defaultAndroidMeshName()) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("创建设备网络") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = "为当前设备设置一个简短名称，创建后将一次性显示网络根密钥。",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                OutlinedTextField(
                    value = deviceName,
                    onValueChange = { deviceName = it },
                    label = { Text("本机名称") },
                    placeholder = { Text("例如 phone") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(onClick = { onCreate(deviceName.trim()) }) {
                Text("创建")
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
fun JoinMeshDialog(
    onDismiss: () -> Unit,
    onJoin: (line: String, deviceName: String) -> Unit,
    onShowMessage: (String) -> Unit,
) {
    var code by remember { mutableStateOf("") }
    var deviceName by remember { mutableStateOf(defaultAndroidMeshName()) }
    var showScanner by remember { mutableStateOf(false) }

    if (showScanner) {
        QrScannerDialog(
            onDismiss = { showScanner = false },
            onResult = { scanned ->
                code = scanned.trim()
                showScanner = false
            },
            onError = { msg ->
                showScanner = false
                onShowMessage(msg)
            },
        )
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("加入或接收分享") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                OutlinedTextField(
                    value = code,
                    onValueChange = { code = it },
                    label = { Text("邀请码或分享码") },
                    placeholder = { Text("粘贴链接或点击下方扫码") },
                    maxLines = 3,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedButton(
                    onClick = { showScanner = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Icon(Icons.Filled.QrCodeScanner, contentDescription = null)
                    Text("扫描二维码", modifier = Modifier.padding(start = TsubasaXSpacing.Sm))
                }
                OutlinedTextField(
                    value = deviceName,
                    onValueChange = { deviceName = it },
                    label = { Text("本机名称（可选）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                enabled = code.isNotBlank(),
                onClick = { onJoin(code.trim(), deviceName.trim()) },
            ) {
                Text("加入")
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
fun InviteDeviceDialog(
    onDismiss: () -> Unit,
    onInvite: (role: String, ownerKey: String) -> Unit,
) {
    var selectedRole by remember { mutableStateOf("own") }
    var ownerKey by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("邀请新设备") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = "选择新设备角色，生成 24 小时一次性邀请码。",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                    FilterChip(
                        selected = selectedRole == "own",
                        onClick = { selectedRole = "own" },
                        label = { Text("常用设备") },
                    )
                    FilterChip(
                        selected = selectedRole == "server",
                        onClick = { selectedRole = "server" },
                        label = { Text("服务器节点") },
                    )
                }
                OutlinedTextField(
                    value = ownerKey,
                    onValueChange = { ownerKey = it },
                    label = { Text("网络根密钥（无管理权限时填写）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(onClick = { onInvite(selectedRole, ownerKey.trim()) }) {
                Text("生成邀请码")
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
fun ShareNodeDialog(
    node: MeshPeerNode,
    discoveredThings: List<MeshServiceThing>,
    initialTarget: String? = null,
    onDismiss: () -> Unit,
    onConfirm: (targets: List<String>, title: String, ownerKey: String) -> Unit,
) {
    val defaultTarget =
        initialTarget?.takeIf { it.isNotBlank() }
            ?: discoveredThings.firstOrNull()?.let { "${node.name}:${it.port}" }
            ?: if (node.isExitEligible()) "${node.name}:*" else "${node.name}:80"
    var targetInput by remember(node.id, initialTarget) { mutableStateOf(defaultTarget) }
    var ownerKey by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("创建 24 小时临时分享") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = "仅开放指定端口或出口给访客，24 小时后自动失效。",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                ShareTargetPresetRow(
                    node = node,
                    discoveredThings = discoveredThings,
                    currentTarget = targetInput,
                    onPick = { targetInput = it },
                )
                OutlinedTextField(
                    value = targetInput,
                    onValueChange = { targetInput = it },
                    label = { Text("分享目标（设备:端口 或 设备:*）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = ownerKey,
                    onValueChange = { ownerKey = it },
                    label = { Text("网络根密钥（可选）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                enabled = targetInput.isNotBlank(),
                onClick = {
                    val targets =
                        targetInput
                            .split(',', ' ')
                            .map { it.trim() }
                            .filter { it.isNotEmpty() }
                    onConfirm(targets, "临时分享：${node.name}", ownerKey.trim())
                },
            ) {
                Text("生成分享码")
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
private fun ShareTargetPresetRow(
    node: MeshPeerNode,
    discoveredThings: List<MeshServiceThing>,
    currentTarget: String,
    onPick: (String) -> Unit,
) {
    val presets =
        buildList {
            discoveredThings.take(2).forEach { thing ->
                val label = thing.title.ifBlank { thing.program }.ifBlank { "端口 ${thing.port}" }
                add("$label (${thing.port})" to "${node.name}:${thing.port}")
            }
            if (node.isExitEligible()) {
                add("作为出口" to "${node.name}:*")
            }
        }
    if (presets.isEmpty()) return
    Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        presets.forEach { (label, value) ->
            FilterChip(
                selected = currentTarget == value,
                onClick = { onPick(value) },
                label = { Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            )
        }
    }
}

@Composable
fun EditMeshNodeDialog(
    node: MeshPeerNode,
    onDismiss: () -> Unit,
    onSave: (name: String, role: String, behind: List<String>, ownerKey: String) -> Unit,
) {
    var nameInput by remember(node.id) { mutableStateOf(node.name) }
    var rolePreset by remember(node.id) { mutableStateOf(inferRolePreset(node)) }
    var behindInput by remember(node.id) { mutableStateOf(node.behind.joinToString(", ")) }
    var ownerKey by remember { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("编辑设备：${node.name}") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                OutlinedTextField(
                    value = nameInput,
                    onValueChange = { nameInput = it },
                    label = { Text("设备名称") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                    FilterChip(
                        selected = rolePreset == "",
                        onClick = { rolePreset = "" },
                        label = { Text("保持角色") },
                    )
                    FilterChip(
                        selected = rolePreset == "own",
                        onClick = { rolePreset = "own" },
                        label = { Text("常用设备") },
                    )
                    FilterChip(
                        selected = rolePreset == "server",
                        onClick = { rolePreset = "server" },
                        label = { Text("服务器") },
                    )
                }
                OutlinedTextField(
                    value = behindInput,
                    onValueChange = { behindInput = it },
                    label = { Text("后方子网（CIDR，逗号分隔）") },
                    placeholder = { Text("例如 192.168.1.0/24") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = ownerKey,
                    onValueChange = { ownerKey = it },
                    label = { Text("网络根密钥（可选）") },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    val cidrs =
                        behindInput
                            .split(',', ' ')
                            .map { it.trim() }
                            .filter { it.isNotEmpty() }
                    onSave(nameInput.trim(), rolePreset, cidrs, ownerKey.trim())
                },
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
fun OwnerKeyRevealDialog(
    created: MeshCreateResponse,
    onDismiss: () -> Unit,
    onCopied: () -> Unit,
) {
    val context = LocalContext.current
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("请立即备份网络根密钥") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = "此根密钥仅显示一次且不会保存在本机。请离线妥善保管，丢失后将无法恢复网络管理权限。",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.error,
                )
                Text(
                    text = created.ownerKey,
                    style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
                    modifier =
                        Modifier
                            .fillMaxWidth()
                            .background(
                                MaterialTheme.colorScheme.surfaceContainerHigh,
                                RoundedCornerShape(TsubasaXRadius.Sm),
                            ).padding(TsubasaXSpacing.Md),
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    copyTextToClipboard(context, "Mesh Owner Key", created.ownerKey)
                    onCopied()
                },
            ) {
                Text("复制根密钥")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("我已备份")
            }
        },
    )
}

@Composable
fun MeshCodeQrDialog(
    display: MeshShareCodeDisplay,
    onDismiss: () -> Unit,
    onCopied: () -> Unit,
) {
    val context = LocalContext.current
    var bitmap by remember(display.code) { mutableStateOf<Bitmap?>(null) }

    LaunchedEffect(display.code) {
        bitmap =
            withContext(Dispatchers.Default) {
                try {
                    QrCodeCodec.encodeBitmap(display.code, 512)
                } catch (_: Exception) {
                    null
                }
            }
    }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(display.title) },
        text = {
            Column(
                modifier = Modifier.fillMaxWidth(),
                horizontalAlignment = Alignment.CenterHorizontally,
                verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
            ) {
                val qr = bitmap
                if (qr != null) {
                    Image(
                        bitmap = qr.asImageBitmap(),
                        contentDescription = display.title,
                        modifier =
                            Modifier
                                .size(220.dp)
                                .background(Color.White, RoundedCornerShape(TsubasaXRadius.Sm))
                                .padding(TsubasaXSpacing.Sm),
                    )
                } else {
                    Text("正在生成二维码...", style = MaterialTheme.typography.bodyMedium)
                }
                Text(
                    text = display.subtitle,
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Text(
                    text = display.code,
                    style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
                    maxLines = 2,
                    overflow = TextOverflow.Ellipsis,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    copyTextToClipboard(context, display.title, display.code)
                    onCopied()
                },
            ) {
                Text("复制分享码")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("关闭")
            }
        },
    )
}

internal fun copyTextToClipboard(
    context: Context,
    label: String,
    text: String,
) {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
    clipboard?.setPrimaryClip(ClipData.newPlainText(label, text))
}

internal fun defaultAndroidMeshName(): String {
    val raw =
        Build.MODEL
            ?.trim()
            .orEmpty()
            .lowercase(Locale.ROOT)
    val sanitized =
        raw
            .map { ch -> if (ch in 'a'..'z' || ch in '0'..'9') ch else '-' }
            .joinToString("")
            .trim('-')
            .replace(Regex("-+"), "-")
            .take(24)
    return sanitized.ifEmpty { "android" }
}

private fun inferRolePreset(node: MeshPeerNode): String =
    when {
        node.isExitEligible() -> "server"
        else -> ""
    }

@Composable
fun AddMeshExitDialog(
    exitNode: MeshPeerNode,
    relayPeers: List<MeshPeerNode>,
    onDismiss: () -> Unit,
    onConfirm: (viaNode: String?) -> Unit,
) {
    var selectedVia by remember(exitNode.id) { mutableStateOf<String?>(null) }

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text("添加出口 ${exitNode.internalFqdn()}") },
        text = {
            Column(modifier = Modifier.fillMaxWidth()) {
                Text(
                    text = "选择出口路径",
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(bottom = TsubasaXSpacing.Xs),
                )
                ListItem(
                    modifier = Modifier.clickable { selectedVia = null },
                    leadingContent = {
                        RadioButton(selected = selectedVia == null, onClick = { selectedVia = null })
                    },
                    headlineContent = { Text("直连（默认）") },
                    supportingContent = { Text("直连 -> ${exitNode.internalFqdn()}") },
                )
                relayPeers.forEach { peer ->
                    val chosen = selectedVia == peer.name
                    ListItem(
                        modifier = Modifier.clickable { selectedVia = peer.name },
                        leadingContent = {
                            RadioButton(selected = chosen, onClick = { selectedVia = peer.name })
                        },
                        headlineContent = { Text("经 ${peer.name} 中转") },
                        supportingContent = { Text("经 ${peer.name} 中转 -> ${exitNode.internalFqdn()}") },
                    )
                }
            }
        },
        confirmButton = {
            TextButton(onClick = { onConfirm(selectedVia) }) {
                Text("添加出口")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("取消")
            }
        },
    )
}
