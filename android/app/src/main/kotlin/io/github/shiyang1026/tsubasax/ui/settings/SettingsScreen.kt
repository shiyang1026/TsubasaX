package io.github.shiyang1026.tsubasax.ui.settings

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.os.Build
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.selection.selectable
import androidx.compose.foundation.selection.selectableGroup
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Rule
import androidx.compose.material.icons.filled.Apps
import androidx.compose.material.icons.filled.Backup
import androidx.compose.material.icons.filled.BatteryChargingFull
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Dns
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.LinearProgressIndicator
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.RadioButton
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.LaunchedEffect
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.semantics.Role
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.BuildConfig
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.AppLanguagePreference
import io.github.shiyang1026.tsubasax.model.AppUpdateCheckState
import io.github.shiyang1026.tsubasax.model.AppUpdateRelease
import io.github.shiyang1026.tsubasax.model.AppUpdateResolver
import io.github.shiyang1026.tsubasax.model.PerAppProxyMode
import io.github.shiyang1026.tsubasax.model.ThemeMode
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import java.io.File
import java.util.Locale

enum class SettingsDestination {
    ROOT,
    PER_APP_PROXY,
    RULES_AND_RULESETS,
    NETWORK_DNS_PROTOCOL,
    BACKUP_MIGRATION,
    KEEP_ALIVE_MAINTENANCE,
}

@Composable
fun SettingsScreen(
    uiState: MainUiState,
    onUpdateTheme: (ThemeMode, Boolean) -> Unit,
    onUpdateAppLanguage: (String) -> Unit,
    onCheckForUpdates: () -> Unit,
    onDownloadUpdate: () -> Unit,
    onShowMessage: (String) -> Unit,
    onNavigateSub: (SettingsDestination) -> Unit,
    modifier: Modifier = Modifier,
) {
    val cfg = uiState.config
    LazyColumn(
        modifier = modifier.fillMaxSize(),
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        item(key = "appearance_card") {
            AppearanceSettingsCard(
                themeMode = cfg.themeMode,
                dynamicColor = cfg.dynamicColor,
                onUpdateTheme = onUpdateTheme,
            )
        }
        item(key = "language_card") {
            LanguageSettingsCard(
                selectedLanguage = cfg.appLanguage,
                onSelectLanguage = onUpdateAppLanguage,
            )
        }
        item(key = "feature_entries") {
            ProxyNetworkSettingsCard(uiState = uiState, onNavigateSub = onNavigateSub)
        }
        item(key = "maintenance_entries") {
            MaintenanceSettingsCard(onNavigateSub = onNavigateSub)
        }
        item(key = "app_update_card") {
            AppUpdateSettingsCard(
                updateState = uiState.appUpdateState,
                onCheckForUpdates = onCheckForUpdates,
                onDownloadUpdate = onDownloadUpdate,
                onShowMessage = onShowMessage,
            )
        }
    }
}

@Composable
private fun ProxyNetworkSettingsCard(
    uiState: MainUiState,
    onNavigateSub: (SettingsDestination) -> Unit,
) {
    val cfg = uiState.config
    val perAppSummary =
        when (cfg.perAppProxy.mode) {
            PerAppProxyMode.OFF -> stringResource(R.string.settings_per_app_off)
            PerAppProxyMode.BYPASS ->
                stringResource(R.string.settings_per_app_bypass, cfg.perAppProxy.packages.size)
            PerAppProxyMode.PROXY ->
                stringResource(R.string.settings_per_app_proxy, cfg.perAppProxy.packages.size)
        }
    SectionCard(title = stringResource(R.string.settings_proxy_network_section)) {
        SettingsEntryRow(
            icon = Icons.Filled.Apps,
            title = stringResource(R.string.settings_per_app_title),
            subtitle = perAppSummary,
            onClick = { onNavigateSub(SettingsDestination.PER_APP_PROXY) },
        )
        SettingsEntryRow(
            icon = Icons.AutoMirrored.Filled.Rule,
            title = stringResource(R.string.settings_rules_title),
            subtitle =
                stringResource(
                    R.string.settings_rules_subtitle,
                    cfg.userRules.size,
                    cfg.customRuleSets.size,
                ),
            onClick = { onNavigateSub(SettingsDestination.RULES_AND_RULESETS) },
        )
        SettingsEntryRow(
            icon = Icons.Filled.Dns,
            title = stringResource(R.string.settings_network_dns_title),
            subtitle = stringResource(R.string.settings_network_dns_subtitle),
            onClick = { onNavigateSub(SettingsDestination.NETWORK_DNS_PROTOCOL) },
        )
    }
}

@Composable
private fun MaintenanceSettingsCard(onNavigateSub: (SettingsDestination) -> Unit) {
    SectionCard(title = stringResource(R.string.settings_maintenance_section)) {
        SettingsEntryRow(
            icon = Icons.Filled.Backup,
            title = stringResource(R.string.settings_backup_title),
            subtitle = stringResource(R.string.settings_backup_subtitle),
            onClick = { onNavigateSub(SettingsDestination.BACKUP_MIGRATION) },
        )
        SettingsEntryRow(
            icon = Icons.Filled.BatteryChargingFull,
            title = stringResource(R.string.settings_keep_alive_title),
            subtitle = stringResource(R.string.settings_keep_alive_subtitle),
            onClick = { onNavigateSub(SettingsDestination.KEEP_ALIVE_MAINTENANCE) },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun AppearanceSettingsCard(
    themeMode: ThemeMode,
    dynamicColor: Boolean,
    onUpdateTheme: (ThemeMode, Boolean) -> Unit,
) {
    SectionCard(title = stringResource(R.string.settings_appearance_title)) {
        val modes =
            listOf(
                ThemeMode.SYSTEM to stringResource(R.string.settings_theme_system),
                ThemeMode.LIGHT to stringResource(R.string.settings_theme_light),
                ThemeMode.DARK to stringResource(R.string.settings_theme_dark),
            )
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            modes.forEachIndexed { idx, (mode, label) ->
                SegmentedButton(
                    selected = themeMode == mode,
                    onClick = { onUpdateTheme(mode, dynamicColor) },
                    shape = SegmentedButtonDefaults.itemShape(idx, modes.size),
                ) {
                    Text(label)
                }
            }
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            Row(
                modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Column(modifier = Modifier.weight(1f)) {
                    Text(
                        text = stringResource(R.string.settings_dynamic_color_title),
                        style = MaterialTheme.typography.bodyLarge,
                    )
                    Text(
                        text =
                            stringResource(
                                if (dynamicColor) {
                                    R.string.settings_dynamic_color_on
                                } else {
                                    R.string.settings_dynamic_color_off
                                },
                            ),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
                Switch(
                    checked = dynamicColor,
                    onCheckedChange = { enabled -> onUpdateTheme(themeMode, enabled) },
                )
            }
        }
    }
}

@Composable
private fun LanguageSettingsCard(
    selectedLanguage: String,
    onSelectLanguage: (String) -> Unit,
) {
    val current = AppLanguagePreference.normalize(selectedLanguage)
    val options =
        listOf(
            TsubasaConstants.LANGUAGE_SYSTEM to stringResource(R.string.language_system),
            TsubasaConstants.LANGUAGE_ZH_CN to stringResource(R.string.language_zh_cn),
            TsubasaConstants.LANGUAGE_EN to stringResource(R.string.language_en),
            TsubasaConstants.LANGUAGE_JA to stringResource(R.string.language_ja),
        )
    SectionCard(title = stringResource(R.string.settings_language_title)) {
        Text(
            text = stringResource(R.string.settings_language_subtitle),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Column(modifier = Modifier.fillMaxWidth().selectableGroup()) {
            options.forEach { (tag, label) ->
                val isSelected = current == tag
                Row(
                    modifier =
                        Modifier
                            .fillMaxWidth()
                            .heightIn(min = 48.dp)
                            .selectable(
                                selected = isSelected,
                                onClick = { if (!isSelected) onSelectLanguage(tag) },
                                role = Role.RadioButton,
                            ),
                    verticalAlignment = Alignment.CenterVertically,
                    horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
                ) {
                    RadioButton(selected = isSelected, onClick = null)
                    Text(text = label, style = MaterialTheme.typography.bodyLarge)
                }
            }
        }
    }
}

@Composable
private fun SettingsEntryRow(
    icon: ImageVector,
    title: String,
    subtitle: String,
    onClick: () -> Unit,
) {
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .heightIn(min = 56.dp)
                .clickable(onClick = onClick),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        Icon(
            imageVector = icon,
            contentDescription = null,
            tint = MaterialTheme.colorScheme.primary,
        )
        Column(modifier = Modifier.weight(1f)) {
            Text(
                text = title,
                style = MaterialTheme.typography.bodyLarge,
                fontWeight = FontWeight.Medium,
            )
            Text(
                text = subtitle,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Icon(
            imageVector = Icons.Filled.ChevronRight,
            contentDescription = title,
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

@Composable
private fun AppUpdateSettingsCard(
    updateState: AppUpdateCheckState,
    onCheckForUpdates: () -> Unit,
    onDownloadUpdate: () -> Unit,
    onShowMessage: (String) -> Unit,
) {
    val context = LocalContext.current
    val isBusy = updateState is AppUpdateCheckState.Checking || updateState is AppUpdateCheckState.Downloading
    var autoLaunchedPath by remember { mutableStateOf<String?>(null) }

    LaunchedEffect(updateState) {
        val ready = updateState as? AppUpdateCheckState.ReadyToInstall ?: return@LaunchedEffect
        if (autoLaunchedPath != ready.apkPath) {
            autoLaunchedPath = ready.apkPath
            triggerApkInstall(context, File(ready.apkPath), onShowMessage)
        }
    }

    SectionCard(title = stringResource(R.string.settings_update_section)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text =
                        stringResource(
                            R.string.settings_update_current_version,
                            BuildConfig.VERSION_NAME,
                            BuildConfig.VERSION_CODE,
                        ),
                    style = MaterialTheme.typography.bodyLarge,
                    fontWeight = FontWeight.Medium,
                )
                UpdateStatusSubtitle(updateState = updateState)
            }
            OutlinedButton(
                onClick = onCheckForUpdates,
                enabled = !isBusy,
            ) {
                Text(
                    stringResource(
                        if (isBusy) R.string.settings_update_checking else R.string.settings_update_check_action,
                    ),
                )
            }
        }
        UpdateActionArea(
            updateState = updateState,
            onDownloadUpdate = onDownloadUpdate,
            onInstallApk = { apkPath -> triggerApkInstall(context, File(apkPath), onShowMessage) },
            onOpenUrl = { url -> openGitHubUpdateUrl(context, url, onShowMessage) },
        )
    }
}

@Composable
private fun UpdateStatusSubtitle(updateState: AppUpdateCheckState) {
    when (updateState) {
        AppUpdateCheckState.Idle ->
            Text(
                text = stringResource(R.string.settings_update_idle_hint),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )

        AppUpdateCheckState.Checking ->
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs),
            ) {
                CircularProgressIndicator(modifier = Modifier.size(14.dp), strokeWidth = 2.dp)
                Text(
                    text = stringResource(R.string.settings_update_checking_hint),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }

        is AppUpdateCheckState.UpToDate ->
            Text(
                text = stringResource(R.string.settings_update_up_to_date, updateState.currentVersion),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.primary,
            )

        is AppUpdateCheckState.Available ->
            Text(
                text = stringResource(R.string.settings_update_available, updateState.release.version),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.primary,
                fontWeight = FontWeight.Medium,
            )

        is AppUpdateCheckState.Downloading -> {
            val pct =
                if (updateState.totalBytes > 0L) {
                    ((updateState.downloadedBytes * 100L) / updateState.totalBytes).coerceIn(0L, 100L).toInt()
                } else {
                    0
                }
            Text(
                text = stringResource(R.string.settings_update_downloading, updateState.release.version, pct),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.primary,
            )
        }

        is AppUpdateCheckState.ReadyToInstall ->
            Text(
                text = stringResource(R.string.settings_update_ready_install, updateState.release.version),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.primary,
                fontWeight = FontWeight.Medium,
            )

        is AppUpdateCheckState.Error ->
            Text(
                text = stringResource(R.string.settings_update_error, updateState.message),
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.error,
            )
    }
}

@Composable
private fun UpdateActionArea(
    updateState: AppUpdateCheckState,
    onDownloadUpdate: () -> Unit,
    onInstallApk: (String) -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    when (updateState) {
        is AppUpdateCheckState.Available ->
            UpdateAvailableActions(
                release = updateState.release,
                onDownloadUpdate = onDownloadUpdate,
                onOpenUrl = onOpenUrl,
            )

        is AppUpdateCheckState.Downloading ->
            if (updateState.totalBytes > 0L) {
                val progress =
                    (updateState.downloadedBytes.toFloat() / updateState.totalBytes.toFloat()).coerceIn(0f, 1f)
                LinearProgressIndicator(progress = { progress }, modifier = Modifier.fillMaxWidth())
            } else {
                LinearProgressIndicator(modifier = Modifier.fillMaxWidth())
            }

        is AppUpdateCheckState.ReadyToInstall ->
            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
            ) {
                Button(
                    modifier = Modifier.weight(1f),
                    onClick = { onInstallApk(updateState.apkPath) },
                ) {
                    Text(stringResource(R.string.settings_update_install_now))
                }
                OutlinedButton(onClick = { onOpenUrl(updateState.release.htmlUrl) }) {
                    Text(stringResource(R.string.settings_update_open_release))
                }
            }

        else -> Unit
    }
}

@Composable
private fun UpdateAvailableActions(
    release: AppUpdateRelease,
    onDownloadUpdate: () -> Unit,
    onOpenUrl: (String) -> Unit,
) {
    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
        val assetSummary = formatUpdateAssetSummary(release)
        if (assetSummary != null) {
            Text(
                text = assetSummary,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            if (release.canInAppInstall) {
                Button(
                    modifier = Modifier.weight(1f),
                    onClick = onDownloadUpdate,
                ) {
                    Text(stringResource(R.string.settings_update_download_and_install))
                }
                OutlinedButton(onClick = { onOpenUrl(release.htmlUrl) }) {
                    Text(stringResource(R.string.settings_update_open_release))
                }
            } else {
                Button(
                    modifier = Modifier.weight(1f),
                    onClick = { onOpenUrl(release.preferredDownloadUrl) },
                ) {
                    Text(
                        stringResource(
                            if (release.apkDownloadUrl != null) {
                                R.string.settings_update_download_apk
                            } else {
                                R.string.settings_update_open_release
                            },
                        ),
                    )
                }
                if (release.apkDownloadUrl != null) {
                    OutlinedButton(onClick = { onOpenUrl(release.htmlUrl) }) {
                        Text(stringResource(R.string.settings_update_open_release))
                    }
                }
            }
        }
    }
}

private fun triggerApkInstall(
    context: Context,
    apkFile: File,
    onShowMessage: (String) -> Unit,
) {
    when (AndroidApkInstaller.launchApkInstall(context, apkFile)) {
        ApkInstallLaunchResult.LAUNCHED_INSTALLER -> Unit
        ApkInstallLaunchResult.NEEDS_UNKNOWN_SOURCES_PERMISSION ->
            onShowMessage(context.getString(R.string.settings_update_grant_unknown_sources))
        ApkInstallLaunchResult.FILE_MISSING ->
            onShowMessage(context.getString(R.string.settings_update_file_missing))
        ApkInstallLaunchResult.LAUNCH_FAILED ->
            onShowMessage(context.getString(R.string.settings_update_install_failed))
    }
}

private fun formatUpdateAssetSummary(release: AppUpdateRelease): String? {
    val parts =
        buildList {
            release.matchedAbi?.let { add(it) }
            release.apkSizeBytes?.let { bytes ->
                val megabytes = bytes / (1024.0 * 1024.0)
                add(String.format(Locale.ROOT, "%.1f MB", megabytes))
            }
            release.apkFilename?.let { add(it) }
        }
    return parts.takeIf { it.isNotEmpty() }?.joinToString(" · ")
}

private fun openGitHubUpdateUrl(
    context: Context,
    url: String,
    onShowMessage: (String) -> Unit,
) {
    if (!AppUpdateResolver.isAllowedGitHubUrl(url)) {
        onShowMessage(context.getString(R.string.settings_update_open_failed))
        return
    }
    try {
        val intent = Intent(Intent.ACTION_VIEW, Uri.parse(url))
        context.startActivity(intent)
    } catch (_: ActivityNotFoundException) {
        onShowMessage(context.getString(R.string.settings_update_open_failed))
    }
}
