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
import androidx.compose.foundation.rememberScrollState
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.foundation.verticalScroll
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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.MeshCreateResponse
import io.github.shiyang1026.tsubasax.model.MeshNodeNameValidator
import io.github.shiyang1026.tsubasax.model.MeshPeerNode
import io.github.shiyang1026.tsubasax.model.MeshServiceThing
import io.github.shiyang1026.tsubasax.qr.QrCodeCodec
import io.github.shiyang1026.tsubasax.qr.QrScannerDialog
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXRadius
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.MeshShareCodeDisplay
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext

@Composable
internal fun CreateNetworkDialog(
    isSubmitting: Boolean = false,
    error: MeshModalError? = null,
    onDismiss: () -> Unit,
    onCreate: (deviceName: String) -> Unit,
) {
    var deviceName by remember { mutableStateOf(defaultAndroidMeshName()) }
    val nameValid = MeshNodeNameValidator.isValid(deviceName.trim())

    AlertDialog(
        onDismissRequest = { if (!isSubmitting) onDismiss() },
        title = { Text(stringResource(R.string.mesh_dialog_create_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = stringResource(R.string.mesh_dialog_create_desc),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                MeshNodeNameField(
                    value = deviceName,
                    onValueChange = { deviceName = it },
                    label = stringResource(R.string.mesh_dialog_device_name_label),
                    placeholder = stringResource(R.string.mesh_dialog_device_name_placeholder),
                    allowBlank = false,
                    enabled = !isSubmitting,
                    serverSuggestion = error?.suggestion,
                )
                MeshInlineErrorNotice(error = error)
            }
        },
        confirmButton = {
            TextButton(
                enabled = !isSubmitting && nameValid,
                onClick = { onCreate(deviceName.trim()) },
            ) {
                Text(stringResource(R.string.mesh_dialog_create_confirm))
            }
        },
        dismissButton = {
            TextButton(enabled = !isSubmitting, onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}

@Composable
internal fun JoinMeshDialog(
    isSubmitting: Boolean = false,
    error: MeshModalError? = null,
    onDismiss: () -> Unit,
    onJoin: (line: String, deviceName: String) -> Unit,
    onShowMessage: (String) -> Unit,
) {
    var code by remember { mutableStateOf("") }
    var deviceName by remember { mutableStateOf(defaultAndroidMeshName()) }
    var showScanner by remember { mutableStateOf(false) }
    val trimmedName = deviceName.trim()
    val nameValid = trimmedName.isEmpty() || MeshNodeNameValidator.isValid(trimmedName)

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
        onDismissRequest = { if (!isSubmitting) onDismiss() },
        title = { Text(stringResource(R.string.mesh_dialog_join_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                OutlinedTextField(
                    value = code,
                    onValueChange = { code = it },
                    enabled = !isSubmitting,
                    label = { Text(stringResource(R.string.mesh_dialog_code_label)) },
                    placeholder = { Text(stringResource(R.string.mesh_dialog_code_placeholder)) },
                    maxLines = 3,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedButton(
                    enabled = !isSubmitting,
                    onClick = { showScanner = true },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Icon(Icons.Filled.QrCodeScanner, contentDescription = null)
                    Text(
                        stringResource(R.string.mesh_dialog_scan_qr),
                        modifier = Modifier.padding(start = TsubasaXSpacing.Sm),
                    )
                }
                MeshNodeNameField(
                    value = deviceName,
                    onValueChange = { deviceName = it },
                    label = stringResource(R.string.mesh_dialog_device_name_optional_label),
                    placeholder = stringResource(R.string.mesh_dialog_device_name_placeholder),
                    allowBlank = true,
                    enabled = !isSubmitting,
                    serverSuggestion = error?.suggestion,
                )
                MeshInlineErrorNotice(error = error)
            }
        },
        confirmButton = {
            TextButton(
                enabled = !isSubmitting && code.isNotBlank() && nameValid,
                onClick = { onJoin(code.trim(), resolveJoinDeviceName(deviceName)) },
            ) {
                Text(stringResource(R.string.mesh_action_join))
            }
        },
        dismissButton = {
            TextButton(enabled = !isSubmitting, onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}

@Composable
internal fun InviteDeviceDialog(
    initialRole: String = "own",
    canManage: Boolean = false,
    isSubmitting: Boolean = false,
    error: MeshModalError? = null,
    onDismiss: () -> Unit,
    onInvite: (role: String, ownerKey: String) -> Unit,
) {
    var selectedRole by remember(initialRole) { mutableStateOf(initialRole) }
    var ownerKey by remember { mutableStateOf("") }
    var showOwnerKeyField by remember(canManage) { mutableStateOf(!canManage) }

    AlertDialog(
        onDismissRequest = { if (!isSubmitting) onDismiss() },
        title = { Text(stringResource(R.string.mesh_dialog_invite_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = stringResource(R.string.mesh_dialog_invite_desc),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
                    FilterChip(
                        enabled = !isSubmitting,
                        selected = selectedRole == "own",
                        onClick = { selectedRole = "own" },
                        label = { Text(stringResource(R.string.mesh_dialog_role_own)) },
                    )
                    FilterChip(
                        enabled = !isSubmitting,
                        selected = selectedRole == "server",
                        onClick = { selectedRole = "server" },
                        label = { Text(stringResource(R.string.mesh_dialog_role_server_anchor)) },
                    )
                }
                if (showOwnerKeyField) {
                    OutlinedTextField(
                        value = ownerKey,
                        onValueChange = { ownerKey = it },
                        enabled = !isSubmitting,
                        label = { Text(stringResource(R.string.mesh_dialog_owner_key_admin_label)) },
                        singleLine = true,
                        modifier = Modifier.fillMaxWidth(),
                    )
                } else {
                    TextButton(
                        enabled = !isSubmitting,
                        onClick = { showOwnerKeyField = true },
                    ) {
                        Text(stringResource(R.string.mesh_dialog_advanced_owner_key))
                    }
                }
                MeshInlineErrorNotice(error = error)
            }
        },
        confirmButton = {
            TextButton(
                enabled = !isSubmitting,
                onClick = { onInvite(selectedRole, ownerKey.trim()) },
            ) {
                Text(stringResource(R.string.mesh_dialog_invite_confirm))
            }
        },
        dismissButton = {
            TextButton(enabled = !isSubmitting, onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}

@Composable
internal fun ShareNodeDialog(
    node: MeshPeerNode,
    discoveredThings: List<MeshServiceThing>,
    initialTarget: String? = null,
    isSubmitting: Boolean = false,
    error: MeshModalError? = null,
    onDismiss: () -> Unit,
    onConfirm: (targets: List<String>, title: String, ownerKey: String) -> Unit,
) {
    val defaultTarget =
        initialTarget?.takeIf { it.isNotBlank() }
            ?: discoveredThings.firstOrNull()?.let { "${node.name}:${it.port}" }
            ?: if (node.isExitEligible()) "${node.name}:*" else "${node.name}:80"
    var targetInput by remember(node.id, initialTarget) { mutableStateOf(defaultTarget) }
    var ownerKey by remember { mutableStateOf("") }
    val shareTitle = stringResource(R.string.mesh_dialog_share_title_prefix, node.name)

    AlertDialog(
        onDismissRequest = { if (!isSubmitting) onDismiss() },
        title = { Text(stringResource(R.string.mesh_dialog_share_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = stringResource(R.string.mesh_dialog_share_desc),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                ShareTargetPresetRow(
                    node = node,
                    discoveredThings = discoveredThings,
                    currentTarget = targetInput,
                    enabled = !isSubmitting,
                    onPick = { targetInput = it },
                )
                OutlinedTextField(
                    value = targetInput,
                    onValueChange = { targetInput = it },
                    enabled = !isSubmitting,
                    label = { Text(stringResource(R.string.mesh_dialog_share_target_label)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = ownerKey,
                    onValueChange = { ownerKey = it },
                    enabled = !isSubmitting,
                    label = { Text(stringResource(R.string.mesh_dialog_owner_key_optional_label)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                MeshInlineErrorNotice(error = error)
            }
        },
        confirmButton = {
            TextButton(
                enabled = !isSubmitting && targetInput.isNotBlank(),
                onClick = {
                    val targets =
                        targetInput
                            .split(',', ' ')
                            .map { it.trim() }
                            .filter { it.isNotEmpty() }
                    onConfirm(targets, shareTitle, ownerKey.trim())
                },
            ) {
                Text(stringResource(R.string.mesh_dialog_share_confirm))
            }
        },
        dismissButton = {
            TextButton(enabled = !isSubmitting, onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}

@Composable
private fun ShareTargetPresetRow(
    node: MeshPeerNode,
    discoveredThings: List<MeshServiceThing>,
    currentTarget: String,
    enabled: Boolean,
    onPick: (String) -> Unit,
) {
    val asExitLabel = stringResource(R.string.mesh_dialog_share_as_exit)
    val presets =
        buildList {
            discoveredThings.take(2).forEach { thing ->
                val label =
                    thing.title
                        .ifBlank { thing.program }
                        .ifBlank { stringResource(R.string.mesh_detail_port_fallback, thing.port) }
                add("$label (${thing.port})" to "${node.name}:${thing.port}")
            }
            if (node.isExitEligible()) {
                add(asExitLabel to "${node.name}:*")
            }
        }
    if (presets.isEmpty()) return
    Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        presets.forEach { (label, value) ->
            FilterChip(
                enabled = enabled,
                selected = currentTarget == value,
                onClick = { onPick(value) },
                label = { Text(label, maxLines = 1, overflow = TextOverflow.Ellipsis) },
            )
        }
    }
}

@Composable
internal fun EditMeshNodeDialog(
    node: MeshPeerNode,
    isSubmitting: Boolean = false,
    error: MeshModalError? = null,
    onDismiss: () -> Unit,
    onSave: (name: String, role: String, behind: List<String>, ownerKey: String) -> Unit,
) {
    var nameInput by remember(node.id) { mutableStateOf(node.name) }
    var rolePreset by remember(node.id) { mutableStateOf(inferRolePreset(node)) }
    var behindInput by remember(node.id) { mutableStateOf(node.behind.joinToString(", ")) }
    var ownerKey by remember { mutableStateOf("") }
    val nameValid = MeshNodeNameValidator.isValid(nameInput.trim())

    AlertDialog(
        onDismissRequest = { if (!isSubmitting) onDismiss() },
        title = { Text(stringResource(R.string.mesh_dialog_edit_title, node.name)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                MeshNodeNameField(
                    value = nameInput,
                    onValueChange = { nameInput = it },
                    label = stringResource(R.string.mesh_dialog_edit_name_label),
                    allowBlank = false,
                    enabled = !isSubmitting,
                    serverSuggestion = error?.suggestion,
                )
                EditRoleChipsRow(
                    selectedRole = rolePreset,
                    enabled = !isSubmitting,
                    onSelectRole = { rolePreset = it },
                )
                OutlinedTextField(
                    value = behindInput,
                    onValueChange = { behindInput = it },
                    enabled = !isSubmitting,
                    label = { Text(stringResource(R.string.mesh_dialog_edit_behind_label)) },
                    placeholder = { Text(stringResource(R.string.mesh_dialog_edit_behind_placeholder)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                OutlinedTextField(
                    value = ownerKey,
                    onValueChange = { ownerKey = it },
                    enabled = !isSubmitting,
                    label = { Text(stringResource(R.string.mesh_dialog_owner_key_optional_label)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                MeshInlineErrorNotice(error = error)
            }
        },
        confirmButton = {
            TextButton(
                enabled = !isSubmitting && nameValid,
                onClick = {
                    val cidrs =
                        behindInput
                            .split(',', ' ')
                            .map { it.trim() }
                            .filter { it.isNotEmpty() }
                    onSave(nameInput.trim(), rolePreset, cidrs, ownerKey.trim())
                },
            ) {
                Text(stringResource(R.string.action_save))
            }
        },
        dismissButton = {
            TextButton(enabled = !isSubmitting, onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}

@Composable
private fun EditRoleChipsRow(
    selectedRole: String,
    enabled: Boolean,
    onSelectRole: (String) -> Unit,
) {
    Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        FilterChip(
            enabled = enabled,
            selected = selectedRole == "",
            onClick = { onSelectRole("") },
            label = { Text(stringResource(R.string.mesh_dialog_role_keep)) },
        )
        FilterChip(
            enabled = enabled,
            selected = selectedRole == "own",
            onClick = { onSelectRole("own") },
            label = { Text(stringResource(R.string.mesh_dialog_role_own)) },
        )
        FilterChip(
            enabled = enabled,
            selected = selectedRole == "server",
            onClick = { onSelectRole("server") },
            label = { Text(stringResource(R.string.mesh_dialog_role_server_short)) },
        )
    }
}

@Composable
internal fun RevokeMeshNodeDialog(
    targetLabel: String,
    isSubmitting: Boolean = false,
    error: MeshModalError? = null,
    onDismiss: () -> Unit,
    onConfirm: (ownerKey: String) -> Unit,
) {
    var ownerKey by remember(targetLabel) { mutableStateOf("") }

    AlertDialog(
        onDismissRequest = { if (!isSubmitting) onDismiss() },
        title = { Text(stringResource(R.string.mesh_revoke_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = stringResource(R.string.mesh_revoke_msg, targetLabel),
                    style = MaterialTheme.typography.bodyMedium,
                )
                OutlinedTextField(
                    value = ownerKey,
                    onValueChange = { ownerKey = it },
                    enabled = !isSubmitting,
                    label = { Text(stringResource(R.string.mesh_dialog_owner_key_admin_label)) },
                    singleLine = true,
                    modifier = Modifier.fillMaxWidth(),
                )
                MeshInlineErrorNotice(error = error)
            }
        },
        confirmButton = {
            TextButton(
                enabled = !isSubmitting,
                onClick = { onConfirm(ownerKey.trim()) },
            ) {
                Text(stringResource(R.string.mesh_action_revoke), color = MaterialTheme.colorScheme.error)
            }
        },
        dismissButton = {
            TextButton(enabled = !isSubmitting, onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}

@Composable
fun OwnerKeyRevealDialog(
    created: MeshCreateResponse,
    onDismiss: () -> Unit,
    onCopied: () -> Unit,
    onContinueAddDevice: () -> Unit = onDismiss,
) {
    val context = LocalContext.current
    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.mesh_dialog_owner_key_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md)) {
                Text(
                    text = stringResource(R.string.mesh_dialog_owner_key_warning),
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
                OutlinedButton(
                    onClick = {
                        copyTextToClipboard(context, "Mesh Owner Key", created.ownerKey)
                        onCopied()
                    },
                    modifier = Modifier.fillMaxWidth(),
                ) {
                    Text(stringResource(R.string.mesh_dialog_copy_owner_key))
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onContinueAddDevice) {
                Text(stringResource(R.string.mesh_dialog_owner_key_continue_add))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.mesh_dialog_owner_key_done))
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
                modifier = Modifier.fillMaxWidth().verticalScroll(rememberScrollState()),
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
                    Text(
                        stringResource(R.string.mesh_dialog_generating_qr),
                        style = MaterialTheme.typography.bodyMedium,
                    )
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
                if (display.isServerInvite) {
                    ServerInviteGuideBox(
                        inviteCode = display.code,
                        onCopyCommand = { cmd ->
                            copyTextToClipboard(context, "Mesh VPS Command", cmd)
                            onCopied()
                        },
                    )
                }
            }
        },
        confirmButton = {
            TextButton(
                onClick = {
                    copyTextToClipboard(context, display.title, display.code)
                    onCopied()
                },
            ) {
                Text(stringResource(R.string.mesh_dialog_copy_share_code))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.action_close))
            }
        },
    )
}

@Composable
private fun ServerInviteGuideBox(
    inviteCode: String,
    onCopyCommand: (String) -> Unit,
) {
    val command = remember(inviteCode) { buildServerJoinGuideCommand(inviteCode) }
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .background(
                    MaterialTheme.colorScheme.surfaceContainerHigh,
                    RoundedCornerShape(TsubasaXRadius.Sm),
                ).padding(TsubasaXSpacing.Sm),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs),
    ) {
        Text(
            text = stringResource(R.string.mesh_dialog_server_guide_title),
            style = MaterialTheme.typography.labelLarge,
        )
        Text(
            text = stringResource(R.string.mesh_dialog_server_guide_desc),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Text(
            text = command,
            style = MaterialTheme.typography.labelSmall.copy(fontFamily = FontFamily.Monospace),
        )
        OutlinedButton(
            onClick = { onCopyCommand(command) },
            modifier = Modifier.fillMaxWidth(),
        ) {
            Text(stringResource(R.string.mesh_dialog_copy_server_cmd))
        }
    }
}

internal fun copyTextToClipboard(
    context: Context,
    label: String,
    text: String,
) {
    val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
    clipboard?.setPrimaryClip(ClipData.newPlainText(label, text))
}

internal fun defaultAndroidMeshName(model: String? = Build.MODEL): String =
    MeshNodeNameValidator.normalize(
        raw = model.orEmpty(),
        fallback = MeshNodeNameValidator.DEFAULT_ANDROID_FALLBACK,
        maxLength = MeshNodeNameValidator.DEFAULT_ANDROID_MAX_LENGTH,
    )

internal fun resolveJoinDeviceName(
    input: String,
    model: String? = Build.MODEL,
): String = input.trim().ifEmpty { defaultAndroidMeshName(model) }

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
        title = { Text(stringResource(R.string.mesh_dialog_add_exit_title, exitNode.internalFqdn())) },
        text = {
            Column(modifier = Modifier.fillMaxWidth()) {
                Text(
                    text = stringResource(R.string.mesh_dialog_add_exit_path_label),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                    modifier = Modifier.padding(bottom = TsubasaXSpacing.Xs),
                )
                ListItem(
                    modifier = Modifier.clickable { selectedVia = null },
                    leadingContent = {
                        RadioButton(selected = selectedVia == null, onClick = { selectedVia = null })
                    },
                    headlineContent = { Text(stringResource(R.string.mesh_dialog_add_exit_direct)) },
                    supportingContent = {
                        Text(stringResource(R.string.mesh_exit_direct_route, exitNode.name))
                    },
                )
                relayPeers.forEach { peer ->
                    val chosen = selectedVia == peer.name
                    ListItem(
                        modifier = Modifier.clickable { selectedVia = peer.name },
                        leadingContent = {
                            RadioButton(selected = chosen, onClick = { selectedVia = peer.name })
                        },
                        headlineContent = { Text(stringResource(R.string.mesh_dialog_add_exit_via, peer.name)) },
                        supportingContent = {
                            Text(stringResource(R.string.mesh_exit_via_route, peer.name, exitNode.name))
                        },
                    )
                }
            }
        },
        confirmButton = {
            TextButton(onClick = { onConfirm(selectedVia) }) {
                Text(stringResource(R.string.mesh_dialog_add_exit_confirm))
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text(stringResource(R.string.action_cancel))
            }
        },
    )
}
