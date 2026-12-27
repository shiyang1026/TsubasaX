package io.github.shiyang1026.tsubasax.ui.observability

import android.content.Context
import android.content.Intent
import androidx.compose.foundation.BorderStroke
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.Spacer
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.layout.width
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.DeleteSweep
import androidx.compose.material.icons.filled.Pause
import androidx.compose.material.icons.filled.PlayArrow
import androidx.compose.material.icons.filled.Search
import androidx.compose.material.icons.filled.Share
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.DisposableEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.rememberCoroutineScope
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.semantics.selected
import androidx.compose.ui.semantics.semantics
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import androidx.core.content.FileProvider
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.ui.components.EmptyStateCard
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tsubasaColors
import io.github.shiyang1026.tsubasax.ui.viewmodel.LogLevelFilter
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions
import kotlinx.coroutines.launch
import java.io.File
import java.util.Locale

@Composable
fun LogsTab(
    uiState: MainUiState,
    actions: ObservabilityAndSettingsActions,
    onLogsVisibilityChanged: (Boolean) -> Unit,
    onShowMessage: (String) -> Unit,
) {
    val context = LocalContext.current
    val scope = rememberCoroutineScope()
    var levelFilter by rememberSaveable { mutableStateOf(LogLevelFilter.ALL) }
    var searchQuery by rememberSaveable { mutableStateOf("") }
    var exporting by remember { mutableStateOf(false) }

    DisposableEffect(Unit) {
        onLogsVisibilityChanged(true)
        onDispose { onLogsVisibilityChanged(false) }
    }

    val filteredLogs =
        remember(uiState.logEntries, levelFilter, searchQuery) {
            filterLogEntries(uiState.logEntries, levelFilter, searchQuery)
        }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
    ) {
        item(key = "logs_toolbar") {
            LogsToolbar(
                searchQuery = searchQuery,
                levelFilter = levelFilter,
                logsPaused = uiState.logsPaused,
                exporting = exporting,
                onSearchChange = { searchQuery = it },
                onLevelChange = { levelFilter = it },
                onTogglePause = actions::toggleLogsPaused,
                onClear = actions::clearLogs,
                onExportDiagnostics = {
                    exporting = true
                    scope.launch {
                        runDiagnosticsExport(context, actions, onShowMessage)
                        exporting = false
                    }
                },
            )
        }

        if (filteredLogs.isEmpty()) {
            item(key = "logs_empty") {
                EmptyStateCard(
                    title = stringResource(R.string.logs_empty_title),
                    description = stringResource(R.string.logs_empty_desc),
                )
            }
        } else {
            items(filteredLogs.asReversed()) { entry ->
                LogLineCard(entry = entry)
            }
        }
    }
}

@Composable
private fun LogsToolbar(
    searchQuery: String,
    levelFilter: LogLevelFilter,
    logsPaused: Boolean,
    exporting: Boolean,
    onSearchChange: (String) -> Unit,
    onLevelChange: (LogLevelFilter) -> Unit,
    onTogglePause: () -> Unit,
    onClear: () -> Unit,
    onExportDiagnostics: () -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        OutlinedTextField(
            value = searchQuery,
            onValueChange = onSearchChange,
            modifier = Modifier.fillMaxWidth(),
            singleLine = true,
            placeholder = { Text(stringResource(R.string.logs_search_hint)) },
            leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(6.dp),
        ) {
            val allLabel = stringResource(R.string.logs_level_all)
            LogLevelFilter.entries.forEach { level ->
                val isSelected = levelFilter == level
                CompactLevelChip(
                    label = if (level == LogLevelFilter.ALL) allLabel else level.label,
                    selected = isSelected,
                    onClick = { onLevelChange(level) },
                    modifier = Modifier.weight(1f),
                )
            }
        }
        LogsActionButtonsRow(
            logsPaused = logsPaused,
            exporting = exporting,
            onTogglePause = onTogglePause,
            onClear = onClear,
            onExportDiagnostics = onExportDiagnostics,
        )
    }
}

@Composable
private fun LogsActionButtonsRow(
    logsPaused: Boolean,
    exporting: Boolean,
    onTogglePause: () -> Unit,
    onClear: () -> Unit,
    onExportDiagnostics: () -> Unit,
) {
    val compactPadding = PaddingValues(horizontal = 8.dp, vertical = 8.dp)
    Row(
        modifier = Modifier.fillMaxWidth(),
        horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
    ) {
        OutlinedButton(
            onClick = onTogglePause,
            modifier = Modifier.weight(1f),
            contentPadding = compactPadding,
        ) {
            Icon(
                imageVector = if (logsPaused) Icons.Filled.PlayArrow else Icons.Filled.Pause,
                contentDescription = null,
                modifier = Modifier.size(16.dp),
            )
            Spacer(modifier = Modifier.width(4.dp))
            Text(
                stringResource(if (logsPaused) R.string.logs_action_resume else R.string.logs_action_pause),
                maxLines = 1,
                softWrap = false,
            )
        }
        OutlinedButton(
            onClick = onClear,
            modifier = Modifier.weight(1f),
            contentPadding = compactPadding,
        ) {
            Icon(Icons.Filled.DeleteSweep, contentDescription = null, modifier = Modifier.size(16.dp))
            Spacer(modifier = Modifier.width(4.dp))
            Text(stringResource(R.string.logs_action_clear), maxLines = 1, softWrap = false)
        }
        OutlinedButton(
            enabled = !exporting,
            onClick = onExportDiagnostics,
            modifier = Modifier.weight(1f),
            contentPadding = compactPadding,
        ) {
            Icon(Icons.Filled.Share, contentDescription = null, modifier = Modifier.size(16.dp))
            Spacer(modifier = Modifier.width(4.dp))
            Text(stringResource(R.string.logs_action_diagnostics), maxLines = 1, softWrap = false)
        }
    }
}

@Composable
private fun CompactLevelChip(
    label: String,
    selected: Boolean,
    onClick: () -> Unit,
    modifier: Modifier = Modifier,
) {
    val shape = RoundedCornerShape(10.dp)
    Surface(
        shape = shape,
        color =
            if (selected) {
                MaterialTheme.colorScheme.secondaryContainer
            } else {
                MaterialTheme.colorScheme.surface
            },
        border =
            if (selected) {
                null
            } else {
                BorderStroke(1.dp, MaterialTheme.colorScheme.outlineVariant)
            },
        modifier =
            modifier
                .heightIn(min = 48.dp)
                .clip(shape)
                .semantics { this.selected = selected }
                .clickable(role = Role.Tab, onClick = onClick),
    ) {
        Box(
            contentAlignment = Alignment.Center,
            modifier = Modifier.padding(horizontal = 4.dp, vertical = 8.dp),
        ) {
            Text(
                text = label,
                style = MaterialTheme.typography.labelSmall,
                fontWeight = if (selected) FontWeight.SemiBold else FontWeight.Medium,
                color =
                    if (selected) {
                        MaterialTheme.colorScheme.onSecondaryContainer
                    } else {
                        MaterialTheme.colorScheme.onSurfaceVariant
                    },
                maxLines = 1,
                softWrap = false,
            )
        }
    }
}

@Composable
private fun LogLineCard(entry: TsubasaXLogEntry) {
    val palette = MaterialTheme.tsubasaColors
    val levelColor =
        when (entry.level.uppercase(Locale.ROOT)) {
            "ERROR" -> palette.danger
            "WARN" -> palette.warning
            "DEBUG" -> MaterialTheme.colorScheme.onSurfaceVariant
            else -> palette.brand
        }

    SectionCard {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Text(
                text = "[${entry.level}] ${entry.tag}",
                style = MaterialTheme.typography.labelMedium,
                color = levelColor,
            )
            Text(
                text = formatLogTimestamp(entry.timestamp),
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Text(
            text = stripAnsiEscapeCodes(entry.message),
            style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
        )
    }
}

internal fun formatLogTimestamp(raw: String): String {
    val trimmed = raw.trim()
    if (trimmed.isEmpty()) return ""
    val tIdx = trimmed.indexOf('T')
    val timePart = if (tIdx >= 0 && tIdx + 1 < trimmed.length) trimmed.substring(tIdx + 1) else trimmed
    val noZone = timePart.removeSuffix("Z").substringBefore('+').substringBefore('-')
    val dotIdx = noZone.indexOf('.')
    return if (dotIdx >= 0) {
        val fracEnd = minOf(dotIdx + 4, noZone.length)
        noZone.substring(0, fracEnd)
    } else {
        noZone
    }
}

internal fun stripAnsiEscapeCodes(raw: String): String {
    if (!raw.contains('\u001B')) return raw
    val out = StringBuilder(raw.length)
    var i = 0
    while (i < raw.length) {
        if (raw[i] == '\u001B' && i + 1 < raw.length && raw[i + 1] == '[') {
            i += 2
            while (i < raw.length && raw[i].code !in 0x40..0x7E) {
                i++
            }
            if (i < raw.length) i++
        } else {
            out.append(raw[i])
            i++
        }
    }
    return out.toString()
}

internal fun filterLogEntries(
    entries: List<TsubasaXLogEntry>,
    levelFilter: LogLevelFilter,
    query: String,
): List<TsubasaXLogEntry> {
    val needle = query.trim()
    return entries.filter { entry ->
        val levelOk =
            levelFilter == LogLevelFilter.ALL ||
                entry.level.equals(levelFilter.name, ignoreCase = true)
        if (!levelOk) return@filter false
        if (needle.isEmpty()) return@filter true
        entry.tag.contains(needle, ignoreCase = true) ||
            entry.message.contains(needle, ignoreCase = true)
    }
}

private suspend fun runDiagnosticsExport(
    context: Context,
    actions: ObservabilityAndSettingsActions,
    onShowMessage: (String) -> Unit,
) {
    actions
        .exportDiagnosticBundle()
        .onSuccess { res ->
            shareDiagnosticZip(context, res.outputFile)
            onShowMessage(
                context.getString(
                    R.string.logs_export_success,
                    TrafficFormatter.formatBytes(res.sizeBytes),
                ),
            )
        }.onFailure { err ->
            val detail = err.message ?: context.getString(R.string.logs_unknown_error)
            onShowMessage(context.getString(R.string.logs_export_failed, detail))
        }
}

private fun shareDiagnosticZip(
    context: Context,
    zipFile: File,
) {
    val authority = "${context.packageName}.fileprovider"
    val uri = FileProvider.getUriForFile(context, authority, zipFile)
    val intent =
        Intent(Intent.ACTION_SEND).apply {
            type = "application/zip"
            putExtra(Intent.EXTRA_STREAM, uri)
            putExtra(Intent.EXTRA_SUBJECT, context.getString(R.string.logs_share_subject))
            addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
        }
    context.startActivity(Intent.createChooser(intent, context.getString(R.string.logs_share_chooser)))
}
