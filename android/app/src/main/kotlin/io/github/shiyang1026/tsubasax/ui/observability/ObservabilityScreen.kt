package io.github.shiyang1026.tsubasax.ui.observability

import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableIntStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun ObservabilityScreen(
    uiState: MainUiState,
    actions: ObservabilityAndSettingsActions,
    onLogsVisibilityChanged: (Boolean) -> Unit,
    onShowMessage: (String) -> Unit,
    modifier: Modifier = Modifier,
) {
    var selectedSegment by rememberSaveable { mutableIntStateOf(0) }

    Column(modifier = modifier.fillMaxSize()) {
        SingleChoiceSegmentedButtonRow(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Sm),
        ) {
            val segmentLabels =
                listOf(
                    stringResource(R.string.obs_tab_connections),
                    stringResource(R.string.obs_tab_dns_rules),
                    stringResource(R.string.obs_tab_logs),
                )
            segmentLabels.forEachIndexed { idx, label ->
                SegmentedButton(
                    selected = selectedSegment == idx,
                    onClick = { selectedSegment = idx },
                    shape = SegmentedButtonDefaults.itemShape(index = idx, count = 3),
                ) {
                    Text(label)
                }
            }
        }

        when (selectedSegment) {
            0 -> ConnectionsTab(uiState = uiState, actions = actions)
            1 -> DnsAndRulesTab(uiState = uiState, actions = actions)
            else ->
                LogsTab(
                    uiState = uiState,
                    actions = actions,
                    onLogsVisibilityChanged = onLogsVisibilityChanged,
                    onShowMessage = onShowMessage,
                )
        }
    }
}
