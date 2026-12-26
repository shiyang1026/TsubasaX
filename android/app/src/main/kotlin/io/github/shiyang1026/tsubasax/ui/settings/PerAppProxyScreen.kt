package io.github.shiyang1026.tsubasax.ui.settings

import android.graphics.Bitmap
import androidx.compose.foundation.Image
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Box
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.Android
import androidx.compose.material.icons.filled.Lock
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.Checkbox
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.FilterChip
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.asImageBitmap
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.apps.InstalledAppFilter
import io.github.shiyang1026.tsubasax.apps.InstalledAppItem
import io.github.shiyang1026.tsubasax.apps.InstalledAppRepository
import io.github.shiyang1026.tsubasax.model.PerAppProxyMode
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun PerAppProxyScreen(
    uiState: MainUiState,
    appRepository: InstalledAppRepository,
    onLoadApps: () -> Unit,
    onSetMode: (PerAppProxyMode) -> Unit,
    onTogglePackage: (String) -> Unit,
    onBack: () -> Unit,
) {
    var searchQuery by rememberSaveable { mutableStateOf("") }
    var showSystemApps by rememberSaveable { mutableStateOf(false) }

    LaunchedEffect(Unit) {
        if (uiState.installedApps.isEmpty()) {
            onLoadApps()
        }
    }

    val perApp = uiState.config.perAppProxy
    val filteredApps =
        remember(uiState.installedApps, searchQuery, showSystemApps, perApp.packages) {
            InstalledAppFilter.filterAndSort(
                apps = uiState.installedApps,
                query = searchQuery,
                showSystemApps = showSystemApps,
                selectedPackages = perApp.packages,
            )
        }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("分应用代理") },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回设置")
                    }
                },
            )
        },
    ) { innerPadding ->
        Column(modifier = Modifier.fillMaxSize().padding(innerPadding)) {
            PerAppFilterHeader(
                mode = perApp.mode,
                selectedCount = perApp.packages.size,
                searchQuery = searchQuery,
                showSystemApps = showSystemApps,
                onSetMode = onSetMode,
                onSearchChange = { searchQuery = it },
                onToggleSystemApps = { showSystemApps = !showSystemApps },
            )
            if (uiState.isLoadingApps && uiState.installedApps.isEmpty()) {
                Box(modifier = Modifier.fillMaxSize(), contentAlignment = Alignment.Center) {
                    CircularProgressIndicator()
                }
            } else {
                LazyColumn(
                    modifier = Modifier.fillMaxSize(),
                    contentPadding = PaddingValues(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Sm),
                    verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs),
                ) {
                    items(filteredApps, key = { it.packageName }) { app ->
                        InstalledAppRow(
                            item = app,
                            checked = app.packageName in perApp.packages,
                            selectionEnabled = perApp.mode != PerAppProxyMode.OFF && !app.isSelfApp,
                            appRepository = appRepository,
                            onToggle = { onTogglePackage(app.packageName) },
                        )
                    }
                }
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun PerAppFilterHeader(
    mode: PerAppProxyMode,
    selectedCount: Int,
    searchQuery: String,
    showSystemApps: Boolean,
    onSetMode: (PerAppProxyMode) -> Unit,
    onSearchChange: (String) -> Unit,
    onToggleSystemApps: () -> Unit,
) {
    Column(
        modifier = Modifier.padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Sm),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
    ) {
        val modes =
            listOf(
                PerAppProxyMode.OFF to "关闭",
                PerAppProxyMode.BYPASS to "绕过所选",
                PerAppProxyMode.PROXY to "仅代理所选",
            )
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            modes.forEachIndexed { idx, (itemMode, label) ->
                SegmentedButton(
                    selected = mode == itemMode,
                    onClick = { onSetMode(itemMode) },
                    shape = SegmentedButtonDefaults.itemShape(idx, modes.size),
                ) {
                    Text(label)
                }
            }
        }
        OutlinedTextField(
            value = searchQuery,
            onValueChange = onSearchChange,
            modifier = Modifier.fillMaxWidth(),
            singleLine = true,
            placeholder = { Text("搜索应用名称或包名") },
            leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            FilterChip(
                selected = showSystemApps,
                onClick = onToggleSystemApps,
                label = { Text("显示系统应用") },
            )
            Text(
                text = "已勾选 $selectedCount 项",
                style = MaterialTheme.typography.labelMedium,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
private fun InstalledAppRow(
    item: InstalledAppItem,
    checked: Boolean,
    selectionEnabled: Boolean,
    appRepository: InstalledAppRepository,
    onToggle: () -> Unit,
) {
    var iconBitmap by remember(item.packageName) { mutableStateOf<Bitmap?>(null) }

    LaunchedEffect(item.packageName) {
        iconBitmap = appRepository.loadIconBitmap(item.packageName)
    }

    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .heightIn(min = 56.dp)
                .clickable(enabled = selectionEnabled, onClick = onToggle)
                .padding(vertical = TsubasaXSpacing.Xs),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        val bmp = iconBitmap
        if (bmp != null) {
            Image(
                bitmap = bmp.asImageBitmap(),
                contentDescription = null,
                modifier = Modifier.size(36.dp),
            )
        } else {
            Icon(
                imageVector = Icons.Filled.Android,
                contentDescription = null,
                modifier = Modifier.size(36.dp),
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }

        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = item.label,
                style = MaterialTheme.typography.bodyLarge,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
            Text(
                text =
                    if (item.isSelfApp) {
                        "${item.packageName} · 已自动排除防回环"
                    } else {
                        item.packageName
                    },
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
                maxLines = 1,
                overflow = TextOverflow.Ellipsis,
            )
        }

        if (item.isSelfApp) {
            Icon(
                imageVector = Icons.Filled.Lock,
                contentDescription = "本应用已自动排除防回环",
                tint = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        } else {
            Checkbox(
                checked = checked,
                enabled = selectionEnabled,
                onCheckedChange = { onToggle() },
            )
        }
    }
}
