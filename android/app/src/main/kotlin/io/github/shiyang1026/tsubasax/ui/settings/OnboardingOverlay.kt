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
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import io.github.shiyang1026.tsubasax.R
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
                    text = stringResource(R.string.onboarding_welcome),
                    style = MaterialTheme.typography.headlineMedium,
                    fontWeight = FontWeight.Bold,
                )
                Text(
                    text = stringResource(R.string.onboarding_step_progress, step + 1),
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
                TextButton(onClick = onCompleteAndGoHome) { Text(stringResource(R.string.onboarding_skip)) }
                if (step < 2) {
                    Button(onClick = { step++ }) { Text(stringResource(R.string.onboarding_next)) }
                } else {
                    Button(onClick = onCompleteAndGoNodes) { Text(stringResource(R.string.home_go_add_nodes)) }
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
    when (step) {
        0 ->
            SectionCard(title = stringResource(R.string.onboarding_step1_title)) {
                Text(
                    text = stringResource(R.string.onboarding_step1_desc),
                    style = MaterialTheme.typography.bodyMedium,
                )
            }

        1 ->
            SectionCard(title = stringResource(R.string.onboarding_step2_title)) {
                Text(
                    text = stringResource(R.string.onboarding_step2_desc),
                    style = MaterialTheme.typography.bodyMedium,
                )
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                    OutlinedButton(modifier = Modifier.fillMaxWidth(), onClick = onRequestNotifications) {
                        Text(stringResource(R.string.onboarding_grant_notifications))
                    }
                }
            }

        else ->
            SectionCard(title = stringResource(R.string.onboarding_step3_title)) {
                Text(
                    text = stringResource(R.string.onboarding_step3_desc),
                    style = MaterialTheme.typography.bodyMedium,
                )
            }
    }
}
