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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.style.TextOverflow
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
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
                title = { Text(stringResource(R.string.perapp_title)) },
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
            PerAppProxyAppsBody(
                isLoading = uiState.isLoadingApps && uiState.installedApps.isEmpty(),
                filteredApps = filteredApps,
                selectedPackages = perApp.packages,
                mode = perApp.mode,
                appRepository = appRepository,
                onTogglePackage = onTogglePackage,
            )
        }
    }
}

@Composable
private fun PerAppProxyAppsBody(
    isLoading: Boolean,
    filteredApps: List<InstalledAppItem>,
    selectedPackages: Set<String>,
    mode: PerAppProxyMode,
    appRepository: InstalledAppRepository,
    onTogglePackage: (String) -> Unit,
) {
    if (isLoading) {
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
                    checked = app.packageName in selectedPackages,
                    selectionEnabled = mode != PerAppProxyMode.OFF && !app.isSelfApp,
                    appRepository = appRepository,
                    onToggle = { onTogglePackage(app.packageName) },
                )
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
                PerAppProxyMode.OFF to stringResource(R.string.perapp_mode_off),
                PerAppProxyMode.BYPASS to stringResource(R.string.perapp_mode_bypass),
                PerAppProxyMode.PROXY to stringResource(R.string.perapp_mode_proxy),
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
            placeholder = { Text(stringResource(R.string.perapp_search_hint)) },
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
                label = { Text(stringResource(R.string.perapp_show_system)) },
            )
            Text(
                text = stringResource(R.string.perapp_selected_count, selectedCount),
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
        AppIconThumbnail(bitmap = iconBitmap)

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
                        stringResource(R.string.perapp_self_excluded, item.packageName)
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
                contentDescription = stringResource(R.string.perapp_cd_self_excluded),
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

@Composable
private fun AppIconThumbnail(bitmap: Bitmap?) {
    if (bitmap != null) {
        Image(
            bitmap = bitmap.asImageBitmap(),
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
}
