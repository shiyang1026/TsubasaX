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
import androidx.compose.ui.text.font.FontWeight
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
                    actions
                        .exportBackupJson(pendingExportIncludeCreds)
                        .onSuccess { json ->
                            val writeRes = writeUtf8ToUri(context, uri, json)
                            if (writeRes.isSuccess) {
                                onShowMessage("配置备份已导出")
                            } else {
                                onShowMessage("写入文件失败: ${writeRes.exceptionOrNull()?.message ?: "IO 错误"}")
                            }
                        }.onFailure { err ->
                            onShowMessage("生成备份失败: ${err.message ?: "核心未就绪"}")
                        }
                }
            }
        }

    val importLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.OpenDocument()) { uri ->
            if (uri != null) {
                scope.launch {
                    val readRes = readUtf8FromUri(context, uri)
                    readRes
                        .onSuccess { json -> actions.validateBackupImportJson(json) }
                        .onFailure { err -> onShowMessage("读取备份文件失败: ${err.message ?: "IO 错误"}") }
                }
            }
        }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("配置备份与迁移") },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回设置")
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
            SectionCard(title = "导出配置备份") {
                Text(
                    text = "脱敏模式会移除所有节点密码、PSK 与订阅鉴权参数，适合分享排查；含凭据模式适合个人跨设备迁移，请妥善保管文件。",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Row(
                    modifier = Modifier.fillMaxWidth(),
                    horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
                ) {
                    Button(modifier = Modifier.weight(1f), onClick = onExportRedacted) {
                        Text("导出脱敏备份")
                    }
                    OutlinedButton(modifier = Modifier.weight(1f), onClick = onExportFull) {
                        Text("含凭据导出")
                    }
                }
            }
        }
        item(key = "import_card") {
            SectionCard(title = "导入配置备份") {
                Text(
                    text = "导入前将调用 Go Core 校验 Schema 版本与兼容性，并向你展示节点、订阅、规则统计及警告项，确认后覆盖当前配置。",
                    style = MaterialTheme.typography.bodyMedium,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                Button(modifier = Modifier.fillMaxWidth(), onClick = onImportFile) {
                    Text("选择 JSON 备份文件")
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
        title = { Text("确认恢复配置备份") },
        text = {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
                Text(
                    text = "备份摘要（Schema v${validation.schemaVersion}）",
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
                Text("手动节点：${summary.manualNodeCount}（缺少凭据 ${summary.nodesMissingCredentials}）")
                Text("订阅数量：${summary.subscriptionCount}（已脱敏 ${summary.subscriptionsRedacted}）")
                val extraCounts =
                    "自定义规则：${summary.userRuleCount} · " +
                        "策略组：${summary.customGroupCount} · " +
                        "规则集：${summary.customRuleSetCount}"
                Text(extraCounts)
                if (validation.migrated) {
                    Text(
                        text = "已从 Schema v${validation.originalSchemaVersion} 自动迁移。",
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.primary,
                    )
                }
                if (validation.warnings.isNotEmpty()) {
                    Text(
                        text = "警告：\n" + validation.warnings.joinToString("\n") { "- $it" },
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.error,
                    )
                }
            }
        },
        confirmButton = {
            TextButton(onClick = onConfirm) {
                Text("确认覆盖导入")
            }
        },
        dismissButton = {
            TextButton(onClick = onDismiss) {
                Text("取消")
            }
        },
    )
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
