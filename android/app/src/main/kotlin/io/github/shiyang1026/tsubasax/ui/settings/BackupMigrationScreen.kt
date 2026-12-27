package io.github.shiyang1026.tsubasax.ui.settings

import android.content.Context
import android.net.Uri
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material3.AlertDialog
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions
import io.github.shiyang1026.tsubasax.ui.viewmodel.PendingBackupImport
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import java.nio.charset.StandardCharsets

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun BackupMigrationScreen(
    uiState: MainUiState,
    actions: ObservabilityAndSettingsActions,
    onShowMessage: (String) -> Unit,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var pendingExportIncludeCreds by remember { mutableStateOf(false) }

    val exportLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.CreateDocument("application/json")) { uri ->
            if (uri != null) {
                scope.launch {
                    handleBackupExport(context, uri, pendingExportIncludeCreds, actions, onShowMessage)
                }
            }
        }

    val importLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
            if (uri != null) {
                scope.launch { handleBackupImport(context, uri, actions, onShowMessage) }
            }
        }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.backup_title)) },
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
        BackupMigrationBody(
            modifier = Modifier.fillMaxSize().padding(innerPadding),
            onExportRedacted = {
                pendingExportIncludeCreds = false
                exportLauncher.launch("tsubasax-backup-redacted.json")
            },
            onExportFull = {
                pendingExportIncludeCreds = true
                exportLauncher.launch("tsubasax-backup-full.json")
            },
            onImportFile = { importLauncher.launch(arrayOf("application/json", "text/plain")) },
        )
    }

    uiState.pendingBackupImport?.let { pending ->
        BackupValidationConfirmDialog(
            pending = pending,
            onDismiss = { actions.resolvePendingBackupImport(confirm = false) },
            onConfirm = { actions.resolvePendingBackupImport(confirm = true) },
        )
    }
}

@Composable
private fun BackupMigrationBody(
    modifier: Modifier,
    onExportRedacted: () -> Unit,
    onExportFull: () -> Unit,
    onImportFile: () -> Unit,
) {
    LazyColumn(
        modifier = modifier,
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        item(key = "export_card") {
            SectionCard(title = stringResource(R.string.backup_export_card)) {
                Text(
                    text = stringResource(R.string.backup_export_desc),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
                ) {
                    Button(modifier = Modifier.weight(1f), onClick = onExportRedacted) {
                        Text(stringResource(R.string.backup_export_redacted))
                    }
                    OutlinedButton(modifier = Modifier.weight(1f), onClick = onExportFull) {
                        Text(stringResource(R.string.backup_export_full))
                    }
                }
            }
        }
        item(key = "import_card") {
            SectionCard(title = stringResource(R.string.backup_import_card)) {
                Text(
                    text = stringResource(R.string.backup_import_desc),
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Button(modifier = Modifier.fillMaxWidth(), onClick = onImportFile) {
                    Text(stringResource(R.string.backup_choose_file))
                }
            }
        }
    }
}

@Composable
private fun BackupValidationConfirmDialog(
    pending: PendingBackupImport,
    onDismiss: () -> Unit,
    onConfirm: () -> Unit,
) {
    val validation = pending.validation
    val summary = validation.summary

    AlertDialog(
        onDismissRequest = onDismiss,
        title = { Text(stringResource(R.string.backup_confirm_title)) },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
                Text(
                    text = stringResource(R.string.backup_summary_schema, validation.schemaVersion),
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    stringResource(
                        R.string.backup_summary_nodes,
                        summary.manualNodeCount,
                        summary.nodesMissingCredentials,
                    ),
                )
                Text(
                    stringResource(
                        R.string.backup_summary_subs,
                        summary.subscriptionCount,
                        summary.subscriptionsRedacted,
                    ),
                )
                Text(
                    stringResource(
                        R.string.backup_summary_extra,
                        summary.userRuleCount,
                        summary.customGroupCount,
                        summary.customRuleSetCount,
                    ),
                )
                if (validation.migrated) {
                    Text(
                        text = stringResource(R.string.backup_migrated_notice, validation.originalSchemaVersion),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
                if (validation.warnings.isNotEmpty()) {
                    val bullets = validation.warnings.joinToString("\n") { "- $it" }
                    Text(
                        text = stringResource(R.string.backup_warnings_header, bullets),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onConfirm) { Text(stringResource(R.string.backup_confirm_overwrite)) }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) { Text(stringResource(R.string.action_cancel)) }
        },
    )
}

private suspend fun handleBackupExport(
    context: Context,
    uri: Uri,
    includeCredentials: Boolean,
    actions: ObservabilityAndSettingsActions,
    onShowMessage: (String) -> Unit,
) {
    actions
        .exportBackupJson(includeCredentials)
        .onSuccess { json ->
            val writeRes = writeUtf8ToUri(context, uri, json)
            if (writeRes.isSuccess) {
                onShowMessage(context.getString(R.string.backup_exported_msg))
            } else {
                val detail = writeRes.exceptionOrNull()?.message ?: context.getString(R.string.backup_io_error)
                onShowMessage(context.getString(R.string.backup_write_failed, detail))
            }
        }.onFailure { err ->
            val detail = err.message ?: context.getString(R.string.nodes_core_not_ready)
            onShowMessage(context.getString(R.string.backup_generate_failed, detail))
        }
}

private suspend fun handleBackupImport(
    context: Context,
    uri: Uri,
    actions: ObservabilityAndSettingsActions,
    onShowMessage: (String) -> Unit,
) {
    readUtf8FromUri(context, uri)
        .onSuccess { json -> actions.validateBackupImportJson(json) }
        .onFailure { err ->
            val detail = err.message ?: context.getString(R.string.backup_io_error)
            onShowMessage(context.getString(R.string.backup_read_failed, detail))
        }
}

private suspend fun writeUtf8ToUri(
    context: Context,
    uri: Uri,
    content: String,
): Result<Unit> =
    withContext(Dispatchers.IO) {
        runCatching {
            context.contentResolver.openOutputStream(uri)?.use { out ->
                out.write(content.toByteArray(StandardCharsets.UTF_8))
                out.flush()
            } ?: error("无法打开目标写入流")
        }
    }

private suspend fun readUtf8FromUri(
    context: Context,
    uri: Uri,
): Result<String> =
    withContext(Dispatchers.IO) {
        runCatching {
            context.contentResolver.openInputStream(uri)?.use { input ->
                input.readBytes().toString(StandardCharsets.UTF_8)
            } ?: error("无法读取备份文件")
        }
    }
