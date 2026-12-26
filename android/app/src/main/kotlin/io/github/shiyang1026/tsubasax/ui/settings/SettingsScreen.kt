package io.github.shiyang1026.tsubasax.ui.settings

import android.os.Build
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.Rule
import androidx.compose.material.icons.filled.Apps
import androidx.compose.material.icons.filled.Backup
import androidx.compose.material.icons.filled.BatteryChargingFull
import androidx.compose.material.icons.filled.ChevronRight
import androidx.compose.material.icons.filled.Dns
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.graphics.vector.ImageVector
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.model.PerAppProxyMode
import io.github.shiyang1026.tsubasax.model.ThemeMode
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState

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
    onNavigateSub: (SettingsDestination) -> Unit,
    modifier: Modifier = Modifier,
) {
    val cfg = uiState.config
    val perAppSummary =
        when (cfg.perAppProxy.mode) {
            PerAppProxyMode.OFF -> "未启用（全部应用走分流）"
            PerAppProxyMode.BYPASS -> "绕过列表（${cfg.perAppProxy.packages.size} 个应用）"
            PerAppProxyMode.PROXY -> "仅代理列表（${cfg.perAppProxy.packages.size} 个应用）"
        }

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
        item(key = "feature_entries") {
            SectionCard(title = "代理与网络设置") {
                SettingsEntryRow(
                    icon = Icons.Filled.Apps,
                    title = "分应用代理",
                    subtitle = perAppSummary,
                    onClick = { onNavigateSub(SettingsDestination.PER_APP_PROXY) },
                )
                SettingsEntryRow(
                    icon = Icons.AutoMirrored.Filled.Rule,
                    title = "自定义规则与规则集",
                    subtitle = "${cfg.userRules.size} 条自定义规则 · ${cfg.customRuleSets.size} 个远程规则集",
                    onClick = { onNavigateSub(SettingsDestination.RULES_AND_RULESETS) },
                )
                SettingsEntryRow(
                    icon = Icons.Filled.Dns,
                    title = "网络、DNS 与高级协议",
                    subtitle = "FakeIP、DoH/DoT/DoQ、IPv6、MTU 与 Tsubasa 全局协议调优",
                    onClick = { onNavigateSub(SettingsDestination.NETWORK_DNS_PROTOCOL) },
                )
            }
        }
        item(key = "maintenance_entries") {
            SectionCard(title = "数据与系统维护") {
                SettingsEntryRow(
                    icon = Icons.Filled.Backup,
                    title = "配置备份与迁移",
                    subtitle = "导出脱敏或含凭据 JSON 备份，经核心校验后安全导入",
                    onClick = { onNavigateSub(SettingsDestination.BACKUP_MIGRATION) },
                )
                SettingsEntryRow(
                    icon = Icons.Filled.BatteryChargingFull,
                    title = "保活引导与系统维护",
                    subtitle = "电池优化白名单、国产 ROM 后台指引、通知权限、隧道修复与许可",
                    onClick = { onNavigateSub(SettingsDestination.KEEP_ALIVE_MAINTENANCE) },
                )
            }
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun AppearanceSettingsCard(
    themeMode: ThemeMode,
    dynamicColor: Boolean,
    onUpdateTheme: (ThemeMode, Boolean) -> Unit,
) {
    SectionCard(title = "外观与主题") {
        val modes = listOf(ThemeMode.SYSTEM to "跟随系统", ThemeMode.LIGHT to "浅色", ThemeMode.DARK to "深色")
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
                    Text("跟随系统壁纸动态配色", style = MaterialTheme.typography.bodyLarge)
                    Text(
                        text = if (dynamicColor) "当前启用 Material You 动态色彩" else "当前使用 TsubasaX 冰川蓝品牌主题",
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
            contentDescription = "进入$title",
            tint = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}
