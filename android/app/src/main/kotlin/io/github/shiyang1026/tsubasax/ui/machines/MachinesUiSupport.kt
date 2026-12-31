package io.github.shiyang1026.tsubasax.ui.machines

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material3.AssistChip
import androidx.compose.material3.Button
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Surface
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontWeight
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.MeshConnectivityDiagnostic
import io.github.shiyang1026.tsubasax.model.MeshNodeNameError
import io.github.shiyang1026.tsubasax.model.MeshNodeNameValidation
import io.github.shiyang1026.tsubasax.model.MeshNodeNameValidator
import io.github.shiyang1026.tsubasax.model.MeshStatusResponse
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXRadius
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.vpn.MeshApiErrorCode
import io.github.shiyang1026.tsubasax.vpn.MeshApiException

internal data class MeshModalError(
    val code: MeshApiErrorCode? = null,
    val fallbackMessage: String = "",
    val suggestion: String? = null,
) {
    companion object {
        fun fromThrowable(err: Throwable): MeshModalError =
            if (err is MeshApiException) {
                MeshModalError(
                    code = err.code,
                    fallbackMessage = err.message.orEmpty(),
                    suggestion = err.suggestion,
                )
            } else {
                MeshModalError(fallbackMessage = err.message.orEmpty())
            }
    }
}

internal fun isSelectedMachineUnavailable(
    selected: SelectedMeshMachine,
    status: MeshStatusResponse?,
): Boolean {
    if (status == null) return false
    val network =
        if (selected.isShare) {
            status.shares.firstOrNull { it.id == selected.networkId }
        } else {
            status.primary?.takeIf {
                selected.networkId == TsubasaConstants.MESH_PRIMARY_NETWORK_ID || it.id == selected.networkId
            }
        } ?: return true
    val matched = network.nodes.firstOrNull { it.id == selected.node.id } ?: return true
    return matched.isRevoked()
}

internal fun resolveLiveSelectedMachine(
    selected: SelectedMeshMachine,
    status: MeshStatusResponse?,
): SelectedMeshMachine {
    if (status == null) return selected
    val network =
        if (selected.isShare) {
            status.shares.firstOrNull { it.id == selected.networkId }
        } else {
            status.primary?.takeIf {
                selected.networkId == TsubasaConstants.MESH_PRIMARY_NETWORK_ID || it.id == selected.networkId
            }
        } ?: return selected
    val updatedNode = network.nodes.firstOrNull { it.id == selected.node.id } ?: return selected
    val isSelf = updatedNode.id == network.self
    val updatedLink = if (isSelf) null else network.linkFromSelfTo(updatedNode.id)
    val updatedRelays = if (selected.isShare) emptyList() else network.eligibleRelayPeers(updatedNode)
    return selected.copy(
        isSelf = isSelf,
        inNetwork = network.joined,
        node = updatedNode,
        linkFromSelf = updatedLink,
        relayPeers = updatedRelays,
    )
}

internal fun buildServerJoinGuideCommand(inviteCode: String): String =
    "tsubasax-node mesh join '$inviteCode'\n" +
        "tsubasax-node mesh change <node-name> -at <PUBLIC_IP:PORT>"

@Composable
internal fun MeshOnboardingStepsCard() {
    val steps =
        listOf(
            R.string.mesh_guide_step1_title to R.string.mesh_guide_step1_desc,
            R.string.mesh_guide_step2_title to R.string.mesh_guide_step2_desc,
            R.string.mesh_guide_step3_title to R.string.mesh_guide_step3_desc,
        )
    Surface(
        shape = RoundedCornerShape(TsubasaXRadius.Tile),
        color = MaterialTheme.colorScheme.surfaceContainerLow,
        modifier = Modifier.fillMaxWidth(),
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(TsubasaXSpacing.Md),
            verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            steps.forEach { (titleRes, descRes) ->
                Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
                    Text(
                        text = stringResource(titleRes),
                        style = MaterialTheme.typography.titleSmall,
                        fontWeight = FontWeight.Medium,
                    )
                    Text(
                        text = stringResource(descRes),
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
        }
    }
}

@Composable
internal fun MeshDiagnosticBanner(
    diagnostic: MeshConnectivityDiagnostic,
    onEnableDht: () -> Unit,
    onAddServerNode: () -> Unit,
) {
    if (diagnostic == MeshConnectivityDiagnostic.HEALTHY) return
    val isNeedsDht = diagnostic == MeshConnectivityDiagnostic.NEEDS_DHT
    val containerColor =
        if (isNeedsDht) {
            MaterialTheme.colorScheme.secondaryContainer
        } else {
            MaterialTheme.colorScheme.tertiaryContainer
        }
    val contentColor =
        if (isNeedsDht) {
            MaterialTheme.colorScheme.onSecondaryContainer
        } else {
            MaterialTheme.colorScheme.onTertiaryContainer
        }
    Surface(
        shape = RoundedCornerShape(TsubasaXRadius.Tile),
        color = containerColor,
        modifier =
            Modifier
                .fillMaxWidth()
                .padding(horizontal = TsubasaXSpacing.Lg, vertical = TsubasaXSpacing.Sm),
    ) {
        Column(
            modifier = Modifier.fillMaxWidth().padding(TsubasaXSpacing.Md),
            verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            Text(
                text =
                    stringResource(
                        if (isNeedsDht) R.string.mesh_diag_needs_dht_title else R.string.mesh_diag_suggest_anchor_title,
                    ),
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
                color = contentColor,
            )
            Text(
                text =
                    stringResource(
                        if (isNeedsDht) R.string.mesh_diag_needs_dht_desc else R.string.mesh_diag_suggest_anchor_desc,
                    ),
                style = MaterialTheme.typography.bodySmall,
                color = contentColor,
            )
            Button(
                onClick = if (isNeedsDht) onEnableDht else onAddServerNode,
                modifier = Modifier.fillMaxWidth(),
            ) {
                Text(
                    stringResource(
                        if (isNeedsDht) {
                            R.string.mesh_diag_enable_dht_action
                        } else {
                            R.string.mesh_diag_add_server_action
                        },
                    ),
                )
            }
        }
    }
}

@Composable
internal fun localizedMeshModalError(error: MeshModalError): String =
    when (error.code) {
        MeshApiErrorCode.INVALID_NODE_NAME -> stringResource(R.string.mesh_err_invalid_node_name)
        MeshApiErrorCode.NAME_CONFLICT -> stringResource(R.string.mesh_err_name_conflict)
        MeshApiErrorCode.ALREADY_JOINED -> stringResource(R.string.mesh_err_already_joined)
        MeshApiErrorCode.NOT_JOINED -> stringResource(R.string.mesh_err_not_joined)
        MeshApiErrorCode.NETWORK_NOT_FOUND -> stringResource(R.string.mesh_err_network_not_found)
        MeshApiErrorCode.INVALID_JOIN_LINE -> stringResource(R.string.mesh_err_invalid_join_line)
        MeshApiErrorCode.MESH_NOT_CONFIGURED -> stringResource(R.string.mesh_err_not_configured)
        MeshApiErrorCode.OWNER_KEY_REQUIRED -> stringResource(R.string.mesh_err_owner_key_required)
        MeshApiErrorCode.INVALID_REQUEST -> stringResource(R.string.mesh_err_invalid_request)
        MeshApiErrorCode.IO_ERROR -> stringResource(R.string.mesh_err_io)
        MeshApiErrorCode.SERVICE_NOT_RUNNING -> stringResource(R.string.mesh_err_service_not_running)
        MeshApiErrorCode.BIND_TIMEOUT -> stringResource(R.string.mesh_err_bind_timeout)
        MeshApiErrorCode.UNKNOWN, null -> error.fallbackMessage
    }

@Composable
internal fun MeshNodeNameField(
    value: String,
    onValueChange: (String) -> Unit,
    label: String,
    placeholder: String? = null,
    allowBlank: Boolean = false,
    enabled: Boolean = true,
    serverSuggestion: String? = null,
) {
    val trimmed = value.trim()
    val validation: MeshNodeNameValidation? =
        if (allowBlank && trimmed.isEmpty()) {
            null
        } else {
            MeshNodeNameValidator.validate(value)
        }
    val showValidationError = validation != null && !validation.isValid
    val effectiveSuggestion =
        validation
            ?.takeIf { !it.isValid }
            ?.suggestion
            ?.takeIf { it != trimmed }
            ?: serverSuggestion?.takeIf { it != trimmed && MeshNodeNameValidator.isValid(it) }

    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
        OutlinedTextField(
            value = value,
            onValueChange = onValueChange,
            enabled = enabled,
            isError = showValidationError,
            label = { Text(label) },
            placeholder = placeholder?.let { { Text(it) } },
            supportingText = {
                Text(
                    text =
                        if (showValidationError) {
                            localizedNodeNameError(validation.error)
                        } else {
                            stringResource(R.string.mesh_name_rule_hint)
                        },
                )
            },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        if (effectiveSuggestion != null) {
            AssistChip(
                enabled = enabled,
                onClick = { onValueChange(effectiveSuggestion) },
                label = { Text(stringResource(R.string.mesh_name_apply_suggestion, effectiveSuggestion)) },
            )
        }
    }
}

@Composable
internal fun MeshInlineErrorNotice(error: MeshModalError?) {
    if (error == null) return
    val text = localizedMeshModalError(error)
    if (text.isBlank()) return
    Text(
        text = text,
        style = MaterialTheme.typography.bodySmall,
        color = MaterialTheme.colorScheme.error,
    )
}

@Composable
private fun localizedNodeNameError(error: MeshNodeNameError?): String =
    when (error) {
        MeshNodeNameError.EMPTY -> stringResource(R.string.mesh_name_err_empty)
        MeshNodeNameError.TOO_LONG -> stringResource(R.string.mesh_name_err_too_long)
        MeshNodeNameError.LEADING_OR_TRAILING_HYPHEN -> stringResource(R.string.mesh_name_err_hyphen)
        MeshNodeNameError.INVALID_CHAR, null -> stringResource(R.string.mesh_name_err_invalid_char)
    }
