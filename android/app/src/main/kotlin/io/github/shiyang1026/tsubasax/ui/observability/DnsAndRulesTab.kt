package io.github.shiyang1026.tsubasax.ui.observability

import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.PaddingValues
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxSize
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.lazy.LazyColumn
import androidx.compose.foundation.lazy.items
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.Search
import androidx.compose.material3.Button
import androidx.compose.material3.CircularProgressIndicator
import androidx.compose.material3.ExperimentalMaterial3Api
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.OutlinedTextField
import androidx.compose.material3.SegmentedButton
import androidx.compose.material3.SegmentedButtonDefaults
import androidx.compose.material3.SingleChoiceSegmentedButtonRow
import androidx.compose.material3.Text
import androidx.compose.material3.TextButton
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.model.DnsDecisionRecord
import io.github.shiyang1026.tsubasax.model.RuleTryResult
import io.github.shiyang1026.tsubasax.ui.components.EmptyStateCard
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.viewmodel.MainUiState
import io.github.shiyang1026.tsubasax.ui.viewmodel.ObservabilityAndSettingsActions
import java.util.Locale

@Composable
fun DnsAndRulesTab(
    uiState: MainUiState,
    actions: ObservabilityAndSettingsActions,
) {
    var dnsQuery by rememberSaveable { mutableStateOf("") }
    var quickRuleDomain by remember { mutableStateOf<String?>(null) }

    val filteredDns =
        remember(uiState.dnsDecisionsSnapshot.decisions, dnsQuery) {
            val needle = dnsQuery.trim().lowercase(Locale.ROOT)
            if (needle.isEmpty()) {
                uiState.dnsDecisionsSnapshot.decisions
            } else {
                uiState.dnsDecisionsSnapshot.decisions.filter { rec ->
                    rec.domain.lowercase(Locale.ROOT).contains(needle) ||
                        rec.server.lowercase(Locale.ROOT).contains(needle) ||
                        rec.resolvedOutbound.lowercase(Locale.ROOT).contains(needle)
                }
            }
        }

    LazyColumn(
        modifier = Modifier.fillMaxSize(),
        contentPadding = PaddingValues(TsubasaXSpacing.Lg),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Md),
    ) {
        item(key = "rule_try_card") {
            RuleTryFormCard(
                isTryingRule = uiState.isTryingRule,
                ruleTryResult = uiState.ruleTryResult,
                onTryRule = actions::tryRule,
            )
        }
        item(key = "dns_header") {
            Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                Text(
                    text = "近期 DNS 决策记录（${filteredDns.size}）",
                    style = MaterialTheme.typography.titleMedium,
                    fontWeight = FontWeight.SemiBold,
                )
                OutlinedTextField(
                    value = dnsQuery,
                    onValueChange = { dnsQuery = it },
                    modifier = Modifier.fillMaxWidth(),
                    singleLine = true,
                    placeholder = { Text("搜索域名、DNS 服务器或出口") },
                    leadingIcon = { Icon(Icons.Filled.Search, contentDescription = null) },
                )
            }
        }
        if (filteredDns.isEmpty()) {
            item(key = "dns_empty") {
                EmptyStateCard(
                    title = "暂无 DNS 决策记录",
                    description = "连接隧道并产生域名解析流量后，将在此展示上游服务器、FakeIP 状态与命中规则。",
                )
            }
        } else {
            items(filteredDns, key = { "${it.id}_${it.timestamp}" }) { rec ->
                DnsDecisionCard(record = rec, onCreateOverride = { quickRuleDomain = rec.domain })
            }
        }
    }

    quickRuleDomain?.let { target ->
        QuickDomainRuleDialog(
            domain = target,
            onDismiss = { quickRuleDomain = null },
            onConfirm = { outbound, reject, closeMatching ->
                actions.addQuickDomainRule(target, outbound, reject, closeMatching)
                quickRuleDomain = null
            },
        )
    }
}

@OptIn(ExperimentalMaterial3Api::class)
@Composable
private fun RuleTryFormCard(
    isTryingRule: Boolean,
    ruleTryResult: RuleTryResult?,
    onTryRule: (domain: String, ip: String, network: String, port: Int) -> Unit,
) {
    var domain by rememberSaveable { mutableStateOf("") }
    var ip by rememberSaveable { mutableStateOf("") }
    var portText by rememberSaveable { mutableStateOf("443") }
    var network by rememberSaveable { mutableStateOf("tcp") }

    SectionCard(title = "内存规则试算") {
        OutlinedTextField(
            value = domain,
            onValueChange = { domain = it },
            label = { Text("目标域名（如 openai.com）") },
            singleLine = true,
            modifier = Modifier.fillMaxWidth(),
        )
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            OutlinedTextField(
                value = ip,
                onValueChange = { ip = it },
                label = { Text("目标 IP（可选）") },
                singleLine = true,
                modifier = Modifier.weight(2f),
            )
            OutlinedTextField(
                value = portText,
                onValueChange = { portText = it },
                label = { Text("端口") },
                singleLine = true,
                modifier = Modifier.weight(1f),
            )
        }
        SingleChoiceSegmentedButtonRow(modifier = Modifier.fillMaxWidth()) {
            listOf("tcp", "udp").forEachIndexed { idx, proto ->
                SegmentedButton(
                    selected = network == proto,
                    onClick = { network = proto },
                    shape = SegmentedButtonDefaults.itemShape(idx, 2),
                ) {
                    Text(proto.uppercase(Locale.US))
                }
            }
        }
        Button(
            onClick = { onTryRule(domain, ip, network, portText.trim().toIntOrNull() ?: 443) },
            enabled = !isTryingRule && (domain.isNotBlank() || ip.isNotBlank()),
            modifier = Modifier.fillMaxWidth(),
        ) {
            if (isTryingRule) {
                CircularProgressIndicator(modifier = Modifier.size(16.dp), strokeWidth = 2.dp)
            } else {
                Text("执行规则试算")
            }
        }
        ruleTryResult?.let { result -> RuleTryResultPanel(result = result) }
    }
}

@Composable
private fun RuleTryResultPanel(result: RuleTryResult) {
    Column(verticalArrangement = Arrangement.spacedBy(4.dp)) {
        Text(
            text = "命中规则：${result.rule.ifBlank { "默认路由" }}",
            style = MaterialTheme.typography.bodyMedium,
            fontWeight = FontWeight.SemiBold,
        )
        val chainText =
            result.chain
                .joinToString(" -> ")
                .ifBlank { result.resolvedOutbound.ifBlank { result.outbound } }
        Text(
            text = "出口链：$chainText",
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.primary,
        )
        val dnsInfo =
            listOfNotNull(
                result.dnsServer?.takeIf { it.isNotBlank() }?.let { "DNS 服务器：$it" },
                result.dnsRule?.takeIf { it.isNotBlank() }?.let { "DNS 规则：$it" },
            ).joinToString(" · ")
        if (dnsInfo.isNotEmpty()) {
            Text(
                text = dnsInfo,
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
    }
}

@Composable
private fun DnsDecisionCard(
    record: DnsDecisionRecord,
    onCreateOverride: () -> Unit,
) {
    SectionCard {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.SpaceBetween,
            verticalAlignment = Alignment.CenterVertically,
        ) {
            Text(
                text = "${record.domain} (${record.queryType})",
                style = MaterialTheme.typography.titleSmall,
                fontWeight = FontWeight.SemiBold,
                modifier = Modifier.weight(1f),
            )
            Text(
                text = "${record.latencyMs} ms",
                style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        val meta =
            buildString {
                append("上游 ${record.server.ifBlank { "-" }}")
                if (record.isFakeIp) append(" · FakeIP")
                if (record.resolvedOutbound.isNotBlank()) append(" · 出口 ${record.resolvedOutbound}")
            }
        Text(
            text = meta,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        if (record.answers.isNotEmpty()) {
            Text(
                text = "应答：${record.answers.joinToString(", ")}",
                style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        if (!record.error.isNullOrBlank()) {
            Text(
                text = "错误：${record.error}",
                style = MaterialTheme.typography.labelSmall,
                color = MaterialTheme.colorScheme.error,
            )
        }
        Row(modifier = Modifier.fillMaxWidth(), horizontalArrangement = Arrangement.End) {
            TextButton(onClick = onCreateOverride, enabled = record.domain.isNotBlank()) {
                Text("创建覆盖规则")
            }
        }
    }
}
