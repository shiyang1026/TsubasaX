package io.github.shiyang1026.tsubasax.ui.settings

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.automirrored.filled.ArrowBack
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material3.Button
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.IconButton
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.Scaffold
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Switch
import androidx.compose.material3.Text
import androidx.compose.material3.TopAppBar
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppDnsInput
import io.github.shiyang1026.tsubasax.model.AppProtocolOptions
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.nodes.ProtocolDraft
import io.github.shiyang1026.tsubasax.ui.nodes.ProtocolOptionsEditorFields
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import java.util.Locale

private data class NetworkDnsDraft(
    val fakeIpEnabled: Boolean,
    val fakeIpv4: String,
    val fakeIpv6: String,
    val remoteProto: String,
    val remoteServer: String,
    val remotePort: String,
    val remotePath: String,
    val directProto: String,
    val directServer: String,
    val directPort: String,
    val directPath: String,
    val bootstrapServer: String,
    val enableIpv6: Boolean,
    val conservativeMtu: Boolean,
    val tunMtu: String,
) {
    fun toDnsInput(): AppDnsInput =
        AppDnsInput(
            disableFakeIp = !fakeIpEnabled,
            fakeIpv4Range = fakeIpv4.trim().ifEmpty { null },
            fakeIpv6Range = fakeIpv6.trim().ifEmpty { null },
            remoteProtocol = remoteProto,
            remoteServer = remoteServer.trim().ifEmpty { null },
            remotePort = remotePort.trim().toIntOrNull() ?: 0,
            remotePath = remotePath.trim().ifEmpty { null },
            directProtocol = directProto,
            directServer = if (directProto == "local") null else directServer.trim().ifEmpty { null },
            directPort = if (directProto == "local") 0 else (directPort.trim().toIntOrNull() ?: 0),
            directPath = if (directProto == "local") null else directPath.trim().ifEmpty { null },
            bootstrapServer = bootstrapServer.trim().ifEmpty { null },
            enableIpv6 = enableIpv6,
        )

    companion object {
        fun fromConfig(config: AppConfig): NetworkDnsDraft =
            NetworkDnsDraft(
                fakeIpEnabled = !config.dns.disableFakeIp,
                fakeIpv4 = config.dns.fakeIpv4Range ?: TsubasaConstants.DEFAULT_FAKEIP_V4,
                fakeIpv6 = config.dns.fakeIpv6Range ?: TsubasaConstants.DEFAULT_FAKEIP_V6,
                remoteProto = normalizeDnsProtocol(config.dns.remoteProtocol, defaultProto = "doh"),
                remoteServer = config.dns.remoteServer.orEmpty(),
                remotePort =
                    config.dns.remotePort
                        .takeIf { it > 0 }
                        ?.toString()
                        .orEmpty(),
                remotePath = config.dns.remotePath.orEmpty(),
                directProto = normalizeDnsProtocol(config.dns.directProtocol, defaultProto = "doh"),
                directServer = config.dns.directServer.orEmpty(),
                directPort =
                    config.dns.directPort
                        .takeIf { it > 0 }
                        ?.toString()
                        .orEmpty(),
                directPath = config.dns.directPath.orEmpty(),
                bootstrapServer = config.dns.bootstrapServer.orEmpty(),
                enableIpv6 = config.dns.enableIpv6,
                conservativeMtu = config.conservativeMtu,
                tunMtu =
                    config.tunMtu
                        .takeIf { it > 0 }
                        ?.toString()
                        .orEmpty(),
            )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
fun NetworkDnsProtocolScreen(
    config: AppConfig,
    onSave: (AppDnsInput, Boolean, Int, AppProtocolOptions?) -> Unit,
    onBack: () -> Unit,
) {
    var draft by remember(config) { mutableStateOf(NetworkDnsDraft.fromConfig(config)) }
    var protocolExpanded by remember { mutableStateOf(false) }
    var protocolDraft by remember(config) { mutableStateOf(ProtocolDraft.fromOptions(config.protocolDefaults)) }

    Scaffold(
        topBar = {
            TopAppBar(
                title = { Text(stringResource(R.string.netdns_title)) },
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
        LazyColumn(
            modifier = Modifier.fillMaxSize().padding(innerPadding),
            contentPadding = PaddingValues(TsubasaXSpacing.Lg),
            verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
        ) {
            item(key = "fakeip_network_card") {
                FakeIpAndTunnelCard(draft = draft, onDraftChange = { draft = it })
            }
            item(key = "remote_dns_card") {
                RemoteDnsCard(draft = draft, onDraftChange = { draft = it })
            }
            item(key = "direct_dns_card") {
                DirectDnsCard(draft = draft, onDraftChange = { draft = it })
            }
            item(key = "protocol_defaults_card") {
                GlobalProtocolDefaultsCard(
                    expanded = protocolExpanded,
                    protocolDraft = protocolDraft,
                    onToggleExpand = { protocolExpanded = !protocolExpanded },
                    onDraftChange = { protocolDraft = it },
                )
            }
            item(key = "save_network_btn") {
                Button(
                    modifier = Modifier.fillMaxWidth(),
                    onClick = {
                        onSave(
                            draft.toDnsInput(),
                            draft.conservativeMtu,
                            draft.tunMtu.trim().toIntOrNull() ?: 0,
                            protocolDraft.toOptionsOrNull(),
                        )
                    },
                ) {
                    Text(stringResource(R.string.netdns_save_apply))
                }
            }
        }
    }
}

@Composable
private fun FakeIpAndTunnelCard(
    draft: NetworkDnsDraft,
    onDraftChange: (NetworkDnsDraft) -> Unit,
) {
    SectionCard(title = stringResource(R.string.netdns_fakeip_card)) {
        LabeledSwitchRow(stringResource(R.string.netdns_enable_fakeip), draft.fakeIpEnabled) {
            onDraftChange(draft.copy(fakeIpEnabled = it))
        }
        if (draft.fakeIpEnabled) {
            OutlinedTextField(
                value = draft.fakeIpv4,
                onValueChange = { onDraftChange(draft.copy(fakeIpv4 = it)) },
                label = { Text(stringResource(R.string.netdns_fakeip_v4)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
            OutlinedTextField(
                value = draft.fakeIpv6,
                onValueChange = { onDraftChange(draft.copy(fakeIpv6 = it)) },
                label = { Text(stringResource(R.string.netdns_fakeip_v6)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
        }
        LabeledSwitchRow(stringResource(R.string.netdns_enable_ipv6), draft.enableIpv6) {
            onDraftChange(draft.copy(enableIpv6 = it))
        }
        LabeledSwitchRow(stringResource(R.string.netdns_conservative_mtu), draft.conservativeMtu) {
            onDraftChange(draft.copy(conservativeMtu = it))
        }
        OutlinedTextField(
            value = draft.tunMtu,
            onValueChange = { onDraftChange(draft.copy(tunMtu = it)) },
            label = { Text(stringResource(R.string.netdns_custom_mtu)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

private fun normalizeDnsProtocol(
    raw: String?,
    defaultProto: String,
): String =
    when (raw?.trim()?.lowercase(Locale.ROOT)) {
        null, "" -> defaultProto
        "https" -> "doh"
        "tls" -> "dot"
        "quic" -> "doq"
        else -> raw.trim().lowercase(Locale.ROOT)
    }

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun RemoteDnsCard(
    draft: NetworkDnsDraft,
    onDraftChange: (NetworkDnsDraft) -> Unit,
) {
    SectionCard(title = stringResource(R.string.netdns_remote_card)) {
        val remoteProtos = listOf("doh" to "DoH", "dot" to "DoT", "doq" to "DoQ")
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            remoteProtos.forEachIndexed { idx, (key, label) ->
                SegmentedButton(
                    selected = draft.remoteProto == key,
                    onClick = { onDraftChange(draft.copy(remoteProto = key)) },
                    shape = SegmentedButtonDefaults.itemShape(idx, remoteProtos.size),
                ) {
                    Text(label)
                }
            }
        }
        OutlinedTextField(
            value = draft.remoteServer,
            onValueChange = { onDraftChange(draft.copy(remoteServer = it)) },
            label = { Text(stringResource(R.string.netdns_remote_host)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
            OutlinedTextField(
                value = draft.remotePort,
                onValueChange = { onDraftChange(draft.copy(remotePort = it)) },
                label = { Text(stringResource(R.string.netdns_port_optional)) },
                singleLine = true,
                modifier = Modifier.weight(1f),
            )
            OutlinedTextField(
                value = draft.remotePath,
                onValueChange = { onDraftChange(draft.copy(remotePath = it)) },
                label = { Text(stringResource(R.string.netdns_doh_path_optional)) },
                singleLine = true,
                modifier = Modifier.weight(2f),
            )
        }
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun DirectDnsCard(
    draft: NetworkDnsDraft,
    onDraftChange: (NetworkDnsDraft) -> Unit,
) {
    SectionCard(title = stringResource(R.string.netdns_direct_card)) {
        val directProtos = listOf("doh" to "DoH", "dot" to "DoT", "udp" to "UDP", "local" to "Local")
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            directProtos.forEachIndexed { idx, (key, label) ->
                SegmentedButton(
                    selected = draft.directProto == key,
                    onClick = { onDraftChange(draft.copy(directProto = key)) },
                    shape = SegmentedButtonDefaults.itemShape(idx, directProtos.size),
                ) {
                    Text(label)
                }
            }
        }
        if (draft.directProto != "local") {
            OutlinedTextField(
                value = draft.directServer,
                onValueChange = { onDraftChange(draft.copy(directServer = it)) },
                label = { Text(stringResource(R.string.netdns_direct_host)) },
                singleLine = true,
                modifier = Modifier.fillMaxWidth(),
            )
            Row(horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                OutlinedTextField(
                    value = draft.directPort,
                    onValueChange = { onDraftChange(draft.copy(directPort = it)) },
                    label = { Text(stringResource(R.string.netdns_port_optional)) },
                    singleLine = true,
                    modifier = Modifier.weight(1f),
                )
                OutlinedTextField(
                    value = draft.directPath,
                    onValueChange = { onDraftChange(draft.copy(directPath = it)) },
                    label = { Text(stringResource(R.string.netdns_doh_path_optional)) },
                    singleLine = true,
                    modifier = Modifier.weight(2f),
                )
            }
        }
        OutlinedTextField(
            value = draft.bootstrapServer,
            onValueChange = { onDraftChange(draft.copy(bootstrapServer = it)) },
            label = { Text(stringResource(R.string.netdns_bootstrap_ip)) },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
    }
}

@Composable
private fun GlobalProtocolDefaultsCard(
    expanded: Boolean,
    protocolDraft: ProtocolDraft,
    onToggleExpand: () -> Unit,
    onDraftChange: (ProtocolDraft) -> Unit,
) {
    SectionCard {
        Row(
            modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp).clickable(onClick = onToggleExpand),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(stringResource(R.string.netdns_protocol_title), style = MaterialTheme.typography.titleMedium)
                Text(
                    text = stringResource(R.string.netdns_protocol_desc),
                    style = MaterialTheme.typography.bodySmall,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
            Icon(
                imageVector = if (expanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
                contentDescription =
                    stringResource(
                        if (expanded) R.string.netdns_cd_collapse_protocol else R.string.netdns_cd_expand_protocol,
                    ),
            )
        }
        AnimatedVisibility(visible = expanded) {
            ProtocolOptionsEditorFields(draft = protocolDraft, onDraftChange = onDraftChange)
        }
    }
}

@Composable
private fun LabeledSwitchRow(
    label: String,
    checked: Boolean,
    onCheckedChange: (Boolean) -> Unit,
) {
    Row(
        modifier = Modifier.fillMaxWidth().heightIn(min = 48.dp),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(text = label, style = MaterialTheme.typography.bodyMedium, modifier = Modifier.weight(1f))
        Switch(checked = checked, onCheckedChange = onCheckedChange)
    }
}
