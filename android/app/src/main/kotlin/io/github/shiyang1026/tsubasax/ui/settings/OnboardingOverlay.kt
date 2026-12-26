package io.github.shiyang1026.tsubasax.ui.settings

import android.Manifest
import android.os.Build
import androidx.activity.compose.rememberLauncherForActivityResult
import androidx.activity.result.contract.ActivityResultContracts
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedButton
import androidx.compose.material3.Scaffold
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing

@Composable
fun OnboardingOverlay(
    onCompleteAndGoHome: () -> Unit,
    onCompleteAndGoNodes: () -> Unit,
) {
    var step by rememberSaveable { mutableIntStateOf(0) }
    val notificationLauncher =
        rememberLauncherForActivityResult(ActivityResultContracts.RequestPermission()) { _ ->
            step = 2
        }

    Scaffold { innerPadding ->
        Column(
            modifier =
                Modifier
                    .fillMaxSize()
                    .padding(innerPadding)
                    .padding(TsubasaXSpacing.Xl),
            verticalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Lg)) {
                Text(
                    text = "欢迎使用 TsubasaX",
                    style = MaterialTheme.typography.headlineMedium,
                    fontWeight = FontWeight.Bold,
                )
                Text(
                    text = "步骤 ${step + 1} / 3",
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.primary,
                )

                OnboardingStepContent(
                    step = step,
                    onRequestNotifications = {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                            notificationLauncher.launch(Manifest.permission.POST_NOTIFICATIONS)
                        }
                    },
                )
            }

            Row(
                modifier = Modifier.fillMaxWidth(),
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                TextButton(onClick = onCompleteAndGoHome) { Text("跳过引导") }
                if (step < 2) {
                    Button(onClick = { step++ }) { Text("下一步") }
                } else {
                    Button(onClick = onCompleteAndGoNodes) { Text("前往添加节点") }
                }
            }
        }
    }
}

@Composable
private fun OnboardingStepContent(
    step: Int,
    onRequestNotifications: () -> Unit,
) {
    val privacyDesc =
        "TsubasaX 将系统 VPN 隧道隔离在独立进程中运行，所有节点凭据与订阅链接均使用 " +
            "Android Keystore 与 Google Tink 加密存储，本地日志与诊断包自动脱敏。"
    when (step) {
        0 ->
            SectionCard(title = "独立进程与本地加密") {
                Text(text = privacyDesc, style = MaterialTheme.typography.bodyMedium)
            }

        1 ->
            SectionCard(title = "通知与系统 VPN 权限") {
                Text(
                    text = "为确保后台隧道连接稳定并显示实时状态，建议授予通知权限。首次启动连接时，系统还会弹出一次 VPN 建立授权确认。",
                    style = MaterialTheme.typography.bodyMedium,
                )
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    OutlinedButton(modifier = Modifier.fillMaxWidth(), onClick = onRequestNotifications) {
                        Text("授予通知权限")
                    }
                }
            }

        else ->
            SectionCard(title = "准备添加首个节点") {
                Text(
                    text = "你可以通过粘贴 tsubasa:// 链接、扫描二维码或添加远程订阅快速完成节点配置。",
                    style = MaterialTheme.typography.bodyMedium,
                )
            }
    }
}
