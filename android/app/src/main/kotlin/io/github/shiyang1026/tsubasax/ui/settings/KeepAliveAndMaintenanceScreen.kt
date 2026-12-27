package io.github.shiyang1026.tsubasax.ui.settings

import android.Manifest
import android.annotation.SuppressLint
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.provider.Settings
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
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.platform.LocalContext
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import androidx.core.content.ContextCompat
import io.github.shiyang1026.tsubasax.BuildConfig
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.ui.components.ConfirmActionDialog
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions

private data class RomKeepAliveGuide(
    val vendor: String,
    val stepsRes: Int,
)

private val ROM_KEEP_ALIVE_GUIDES =
    listOf(
        RomKeepAliveGuide(vendor = "vivo / OriginOS", stepsRes = R.string.keepalive_rom_vivo),
        RomKeepAliveGuide(vendor = "Xiaomi / HyperOS / MIUI", stepsRes = R.string.keepalive_rom_xiaomi),
        RomKeepAliveGuide(vendor = "OPPO / OnePlus / ColorOS", stepsRes = R.string.keepalive_rom_oppo),
        RomKeepAliveGuide(vendor = "Huawei / Honor / HarmonyOS", stepsRes = R.string.keepalive_rom_huawei),
        RomKeepAliveGuide(vendor = "Samsung / OneUI", stepsRes = R.string.keepalive_rom_samsung),
    )

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun KeepAliveAndMaintenanceScreen(
    actions: ObservabilityAndSettingsActions,
    onShowMessage: (String) -> Unit,
    onBack: () -> Unit,
) {
    val context = LocalContext.current
    var batteryIgnored by remember { mutableStateOf(isIgnoringBatteryOptimizations(context)) }
    var notificationsGranted by remember { mutableStateOf(isNotificationsGranted(context)) }
    var showResetConfirm by remember { mutableStateOf(false) }

    val notificationLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { granted ->
            notificationsGranted = granted
            val msgRes =
                if (granted) R.string.keepalive_notif_granted_msg else R.string.keepalive_notif_denied_msg
            onShowMessage(context.getString(msgRes))
        }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.keepalive_title)) },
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
        KeepAliveMaintenanceList(
            modifier = Modifier.fillMaxSize().padding(innerPadding),
            batteryIgnored = batteryIgnored,
            notificationsGranted = notificationsGranted,
            onBatteryAction = {
                if (!batteryIgnored) openBatteryOptimizationRequest(context, onShowMessage)
                batteryIgnored = isIgnoringBatteryOptimizations(context)
            },
            onNotificationAction = {
                if (!notificationsGranted && Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    notificationLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                } else {
                    openAppDetailsSettings(context)
                }
            },
            onRepairTunnel = actions::repairTunnel,
            onClearCache = { actions.clearCacheAndReset(resetConfig = false) },
            onRequestReset = { showResetConfirm = true },
        )
    }

    if (showResetConfirm) {
        ConfirmActionDialog(
            title = stringResource(R.string.keepalive_reset_title),
            message = stringResource(R.string.keepalive_reset_msg),
            confirmText = stringResource(R.string.keepalive_reset_confirm),
            isDestructive = true,
            onDismiss = { showResetConfirm = false },
            onConfirm = {
                actions.clearCacheAndReset(resetConfig = true)
                showResetConfirm = false
            },
        )
    }
}

@Composable
private fun KeepAliveMaintenanceList(
    modifier: Modifier,
    batteryIgnored: Boolean,
    notificationsGranted: Boolean,
    onBatteryAction: () -> Unit,
    onNotificationAction: () -> Unit,
    onRepairTunnel: () -> Unit,
    onClearCache: () -> Unit,
    onRequestReset: () -> Unit,
) {
    LazyColumn(
        modifier = modifier,
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        item(key = "battery_and_notification") {
            SystemPermissionsCard(
                batteryIgnored = batteryIgnored,
                notificationsGranted = notificationsGranted,
                onBatteryAction = onBatteryAction,
                onNotificationAction = onNotificationAction,
            )
        }
        item(key = "rom_guides") { RomKeepAliveGuidesCard() }
        item(key = "maintenance_actions") {
            MaintenanceActionsCard(
                onRepairTunnel = onRepairTunnel,
                onClearCache = onClearCache,
                onRequestReset = onRequestReset,
            )
        }
        item(key = "about_and_license") { AboutAndLicenseCard() }
    }
}

@Composable
private fun SystemPermissionsCard(
    batteryIgnored: Boolean,
    notificationsGranted: Boolean,
    onBatteryAction: () -> Unit,
    onNotificationAction: () -> Unit,
) {
    SectionCard(title = stringResource(R.string.keepalive_perms_title)) {
        StatusActionRow(
            title = stringResource(R.string.keepalive_battery_title),
            status =
                stringResource(
                    if (batteryIgnored) R.string.keepalive_battery_ignored else R.string.keepalive_battery_restricted,
                ),
            actionLabel =
                stringResource(
                    if (batteryIgnored) {
                        R.string.keepalive_action_refresh_status
                    } else {
                        R.string.keepalive_action_authorize
                    },
                ),
            onAction = onBatteryAction,
        )
        HorizontalDivider()
        StatusActionRow(
            title = stringResource(R.string.keepalive_notif_title),
            status =
                stringResource(
                    if (notificationsGranted) R.string.keepalive_notif_granted else R.string.keepalive_notif_denied,
                ),
            actionLabel =
                stringResource(
                    if (notificationsGranted) {
                        R.string.keepalive_action_app_settings
                    } else {
                        R.string.keepalive_action_request_perm
                    },
                ),
            onAction = onNotificationAction,
        )
    }
}

@Composable
private fun RomKeepAliveGuidesCard() {
    SectionCard(title = stringResource(R.string.keepalive_rom_title)) {
        ROM_KEEP_ALIVE_GUIDES.forEachIndexed { idx, guide ->
            if (idx > 0) HorizontalDivider()
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
                Text(
                    text = guide.vendor,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    text = stringResource(guide.stepsRes),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
private fun MaintenanceActionsCard(
    onRepairTunnel: () -> Unit,
    onClearCache: () -> Unit,
    onRequestReset: () -> Unit,
) {
    SectionCard(title = stringResource(R.string.keepalive_maint_title)) {
        Button(modifier = Modifier.fillMaxWidth(), onClick = onRepairTunnel) {
            Text(stringResource(R.string.keepalive_repair_tunnel))
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            OutlinedButton(modifier = Modifier.weight(1f), onClick = onClearCache) {
                Text(stringResource(R.string.keepalive_clear_cache))
            }
            OutlinedButton(modifier = Modifier.weight(1f), onClick = onRequestReset) {
                Text(stringResource(R.string.keepalive_reset_config), color = MaterialTheme.colorScheme.error)
            }
        }
    }
}

@Composable
private fun AboutAndLicenseCard() {
    SectionCard(title = stringResource(R.string.keepalive_about_title)) {
        Text(
            text = "TsubasaX Android v${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.Medium,
        )
        Text(
            text = stringResource(R.string.keepalive_core_desc),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Text(
            text = stringResource(R.string.keepalive_license_notice),
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

@Composable
private fun StatusActionRow(
    title: String,
    status: String,
    actionLabel: String,
    onAction: () -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth(),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Column(modifier = Modifier.weight(1f)) {
            Text(title, style = MaterialTheme.typography.bodyLarge, fontWeight = FontWeight.Medium)
            Text(
                text = status,
                style = MaterialTheme.typography.bodySmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        OutlinedButton(onClick = onAction) {
            Text(actionLabel)
        }
    }
}

private fun isIgnoringBatteryOptimizations(context: Context): Boolean {
    val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager ?: return false
    return pm.isIgnoringBatteryOptimizations(context.packageName)
}

private fun isNotificationsGranted(context: Context): Boolean {
    if (Build.VERSION.SDK_INT < Build.VERSION_CODES.TIRAMISU) return true
    return ContextCompat.checkSelfPermission(context, Manifest.permission.POST_NOTIFICATIONS) ==
        PackageManager.PERMISSION_GRANTED
}

@SuppressLint("BatteryLife")
private fun openBatteryOptimizationRequest(
    context: Context,
    onShowMessage: (String) -> Unit,
) {
    try {
        val intent =
            Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                data = Uri.parse("package:${context.packageName}")
            }
        context.startActivity(intent)
    } catch (_: Exception) {
        try {
            context.startActivity(Intent(Settings.ACTION_IGNORE_BATTERY_OPTIMIZATION_SETTINGS))
        } catch (_: Exception) {
            onShowMessage(context.getString(R.string.keepalive_battery_open_err))
        }
    }
}

private fun openAppDetailsSettings(context: Context) {
    val intent =
        Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
            data = Uri.parse("package:${context.packageName}")
        }
    context.startActivity(intent)
}
