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
import androidx.compose.ui.text.font.FontWeight
import androidx.core.content.ContextCompat
import io.github.shiyang1026.tsubasax.BuildConfig
import io.github.shiyang1026.tsubasax.ui.components.ConfirmActionDialog
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions

private data class RomKeepAliveGuide(
    val vendor: String,
    val steps: String,
)

private val ROM_KEEP_ALIVE_GUIDES =
    listOf(
        RomKeepAliveGuide(
            vendor = "vivo / OriginOS",
            steps = "i 管家 -> 应用管理 -> 权限管理 -> 自启动中允许 TsubasaX；电池 -> 后台耗电管理设为“允许后台高耗电”。",
        ),
        RomKeepAliveGuide(
            vendor = "小米 / HyperOS / MIUI",
            steps = "设置 -> 应用设置 -> 授权管理 -> 自启动管理开启；省电策略设为“无限制”，并在最近任务中锁定应用卡片。",
        ),
        RomKeepAliveGuide(
            vendor = "OPPO / 一加 / ColorOS",
            steps = "设置 -> 应用 -> 自启动允许；电池 -> 应用耗电管理开启“允许完全后台行为”与“允许应用自启动”。",
        ),
        RomKeepAliveGuide(
            vendor = "华为 / 荣耀 / HarmonyOS / EMUI",
            steps = "设置 -> 应用和服务 -> 应用启动管理 -> 关闭 TsubasaX 自动管理，手动勾选“允许自启动、关联启动、后台活动”。",
        ),
        RomKeepAliveGuide(
            vendor = "三星 / OneUI",
            steps = "设置 -> 应用程序 -> TsubasaX -> 电池 -> 设为“不受限制”，并确认未加入深度休眠列表。",
        ),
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
            onShowMessage(if (granted) "已授予通知权限" else "未授予通知权限，可在系统设置中重新开启")
        }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text("保活引导与系统维护") },
                navigationIcon = {
                    IconButton(onClick = onBack) {
                        Icon(Icons.AutoMirrored.Filled.ArrowBack, contentDescription = "返回设置")
                    }
                },
            )
        },
    ) { innerPadding ->
        LazyColumn(
            modifier = Modifier.fillMaxSize().padding(innerPadding),
            contentPadding = PaddingValues(TsubasaXSpacing.Lg),
            verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
        ) {
            item(key = "battery_and_notification") {
                SystemPermissionsCard(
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
                )
            }
            item(key = "rom_guides") { RomKeepAliveGuidesCard() }
            item(key = "maintenance_actions") {
                MaintenanceActionsCard(
                    onRepairTunnel = actions::repairTunnel,
                    onClearCache = { actions.clearCacheAndReset(resetConfig = false) },
                    onRequestReset = { showResetConfirm = true },
                )
            }
            item(key = "about_and_license") { AboutAndLicenseCard() }
        }
    }

    if (showResetConfirm) {
        ConfirmActionDialog(
            title = "重置全部配置",
            message = "确认清空所有节点、订阅、规则、分应用列表并断开当前隧道吗？此操作无法撤销。",
            confirmText = "确认重置",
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
private fun SystemPermissionsCard(
    batteryIgnored: Boolean,
    notificationsGranted: Boolean,
    onBatteryAction: () -> Unit,
    onNotificationAction: () -> Unit,
) {
    SectionCard(title = "系统权限与后台保活") {
        StatusActionRow(
            title = "电池优化白名单",
            status = if (batteryIgnored) "已加入白名单" else "受系统电池优化限制",
            actionLabel = if (batteryIgnored) "刷新状态" else "前往授权",
            onAction = onBatteryAction,
        )
        HorizontalDivider()
        StatusActionRow(
            title = "常驻状态栏通知权限",
            status = if (notificationsGranted) "已授予" else "未授予（可能影响前台服务可见性）",
            actionLabel = if (notificationsGranted) "应用设置" else "申请权限",
            onAction = onNotificationAction,
        )
    }
}

@Composable
private fun RomKeepAliveGuidesCard() {
    SectionCard(title = "国产 ROM 后台保活与自启动说明") {
        ROM_KEEP_ALIVE_GUIDES.forEachIndexed { idx, guide ->
            if (idx > 0) HorizontalDivider()
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
                Text(
                    text = guide.vendor,
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
                Text(
                    text = guide.steps,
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
    SectionCard(title = "故障恢复与清理") {
        Button(modifier = Modifier.fillMaxWidth(), onClick = onRepairTunnel) {
            Text("一键修复并重建隧道")
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            OutlinedButton(modifier = Modifier.weight(1f), onClick = onClearCache) {
                Text("清空缓存")
            }
            OutlinedButton(modifier = Modifier.weight(1f), onClick = onRequestReset) {
                Text("重置配置", color = MaterialTheme.colorScheme.error)
            }
        }
    }
}

@Composable
private fun AboutAndLicenseCard() {
    val licenseNotice =
        "许可声明：AFK-in-RL/tsubasa 采用 PolyForm-Noncommercial-1.0.0 许可，" +
            "仅限非商业用途；其集成严格隔离在可插拔 Outbound 边界内。"
    SectionCard(title = "版本与开源许可") {
        Text(
            text = "TsubasaX Android v${BuildConfig.VERSION_NAME} (${BuildConfig.VERSION_CODE})",
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.Medium,
        )
        Text(
            text = "数据面基于 sing-box 与可插拔 outbound/tsubasa 构建。",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Text(
            text = licenseNotice,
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
            onShowMessage("无法打开系统电池优化页面，请手动在系统设置中配置")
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
