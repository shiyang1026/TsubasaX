package io.github.shiyang1026.tsubasax.ui.home

import androidx.compose.animation.AnimatedVisibility
import androidx.compose.foundation.background
import androidx.compose.foundation.clickable
import androidx.compose.foundation.layout.Arrangement
import androidx.compose.foundation.layout.Column
import androidx.compose.foundation.layout.Row
import androidx.compose.foundation.layout.fillMaxWidth
import androidx.compose.foundation.layout.heightIn
import androidx.compose.foundation.layout.padding
import androidx.compose.foundation.layout.size
import androidx.compose.foundation.shape.RoundedCornerShape
import androidx.compose.material.icons.Icons
import androidx.compose.material.icons.filled.ExpandLess
import androidx.compose.material.icons.filled.ExpandMore
import androidx.compose.material.icons.filled.Shield
import androidx.compose.material.icons.filled.Warning
import androidx.compose.material3.HorizontalDivider
import androidx.compose.material3.Icon
import androidx.compose.material3.MaterialTheme
import androidx.compose.material3.Text
import androidx.compose.runtime.Composable
import androidx.compose.runtime.getValue
import androidx.compose.runtime.mutableStateOf
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.model.HopTelemetry
import io.github.shiyang1026.tsubasax.model.OutboundTelemetry
import io.github.shiyang1026.tsubasax.model.PathTelemetry
import io.github.shiyang1026.tsubasax.model.TelemetryResponse
import io.github.shiyang1026.tsubasax.model.TrafficFormatter
import io.github.shiyang1026.tsubasax.ui.components.SectionCard
import io.github.shiyang1026.tsubasax.ui.components.StatusPill
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXRadius
import io.github.shiyang1026.tsubasax.ui.theme.TsubasaXSpacing
import io.github.shiyang1026.tsubasax.ui.theme.tabularNumbers
import io.github.shiyang1026.tsubasax.ui.theme.tsubasaColors
import java.util.Locale

@Composable
fun TsubasaTelemetryCard(
    telemetry: TelemetryResponse,
    modifier: Modifier = Modifier,
) {
    if (telemetry.outbounds.isEmpty()) return

    SectionCard(
        modifier = modifier,
        title = "Tsubasa 协议遥测",
    ) {
        telemetry.outbounds.forEachIndexed { idx, outbound ->
            if (idx > 0) {
                HorizontalDivider()
            }
            OutboundTelemetryBlock(outbound = outbound)
        }
    }
}

@Composable
private fun OutboundTelemetryBlock(outbound: OutboundTelemetry) {
    var expanded by rememberSaveable(outbound.tag) { mutableStateOf(false) }
    val palette = MaterialTheme.tsubasaColors
    val transportLabel =
        outbound.activeTransport
            .ifBlank { outbound.transport }
            .ifBlank { outbound.channelMode }
            .uppercase(Locale.US)

    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = outbound.tag.ifBlank { "默认通道" },
                    style = MaterialTheme.typography.titleSmall,
                    fontWeight = FontWeight.SemiBold,
                )
                if (outbound.activeServer.isNotBlank()) {
                    Text(
                        text = outbound.activeServer,
                        style = MaterialTheme.typography.bodySmall,
                        color = MaterialTheme.colorScheme.onSurfaceVariant,
                    )
                }
            }
            StatusPill(
                label = if (outbound.fallbackActive) "AnyTLS 回退 ($transportLabel)" else transportLabel,
                icon = if (outbound.fallbackActive) Icons.Filled.Warning else Icons.Filled.Shield,
                tint = if (outbound.fallbackActive) palette.warning else palette.connected,
            )
        }

        TelemetryMetricGrid(outbound = outbound)

        if (outbound.paths.isNotEmpty() || outbound.hops.isNotEmpty()) {
            Row(
                modifier =
                    Modifier
                        .fillMaxWidth()
                        .heightIn(min = 48.dp)
                        .clip(RoundedCornerShape(TsubasaXRadius.Sm))
                        .clickable { expanded = !expanded }
                        .padding(horizontal = TsubasaXSpacing.Sm),
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.SpaceBetween,
            ) {
                Text(
                    text = "路径与中继拓扑（${outbound.paths.size} 路 / ${outbound.hops.size} 跳）",
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.primary,
                )
                Icon(
                    imageVector = if (expanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
                    contentDescription = if (expanded) "收起路径详情" else "展开路径详情",
                    tint = MaterialTheme.colorScheme.primary,
                )
            }

            AnimatedVisibility(visible = expanded) {
                Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
                    if (outbound.paths.isNotEmpty()) {
                        PathsBreakdownList(paths = outbound.paths)
                    }
                    if (outbound.hops.isNotEmpty()) {
                        HopsBreakdownList(hops = outbound.hops)
                    }
                }
            }
        }
    }
}

@Composable
private fun TelemetryMetricGrid(outbound: OutboundTelemetry) {
    val weightedLoss = computeWeightedActiveLoss(outbound)
    val fecSummary =
        buildString {
            append(if (outbound.fecEnabled) "FEC 开" else "FEC 关")
            append(" / ")
            append(if (outbound.harqEnabled) "HARQ 开" else "HARQ 关")
            if (outbound.fecEnabled) {
                append(" (修复 ${outbound.fecRecovered}/${outbound.fecDelivered})")
            }
        }
    val fallbackSummary =
        "回退 ${outbound.fallbackCount} 次 · H3降级 ${outbound.http3DowngradeCount}"

    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            MetricTile(
                label = "活跃丢包率",
                value = TrafficFormatter.formatLossPercent(weightedLoss),
                modifier = Modifier.weight(1f),
            )
            MetricTile(
                label = "瓶颈带宽",
                value = TrafficFormatter.formatMbps(outbound.btlBwMbps),
                modifier = Modifier.weight(1f),
            )
            MetricTile(
                label = "往返延迟",
                value = String.format(Locale.US, "%.0f ms", outbound.rttMs.coerceAtLeast(0.0)),
                modifier = Modifier.weight(1f),
            )
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            MetricTile(
                label = "丢包窗口",
                value = "${outbound.windowLo} .. ${outbound.windowHi}",
                modifier = Modifier.weight(1f),
            )
            MetricTile(
                label = "抗丢包机制",
                value = fecSummary,
                modifier = Modifier.weight(2f),
            )
        }
        Text(
            text = "$fallbackSummary · 活跃流 ${outbound.openStreams} · MTU上限 ${outbound.maxWire}",
            style = MaterialTheme.typography.bodySmall.tabularNumbers(),
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

@Composable
private fun MetricTile(
    label: String,
    value: String,
    modifier: Modifier = Modifier,
) {
    Column(
        modifier =
            modifier
                .background(
                    MaterialTheme.colorScheme.surfaceContainerHigh,
                    RoundedCornerShape(TsubasaXRadius.Sm),
                ).padding(TsubasaXSpacing.Sm),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Text(
            text = label,
            style = MaterialTheme.typography.labelSmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
        Text(
            text = value,
            style = MaterialTheme.typography.bodyMedium.tabularNumbers(),
            fontWeight = FontWeight.SemiBold,
        )
    }
}

@Composable
private fun PathsBreakdownList(paths: List<PathTelemetry>) {
    val palette = MaterialTheme.tsubasaColors
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(
            text = "多路径明细",
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.SemiBold,
        )
        paths.forEach { path ->
            val stateLabel =
                when {
                    path.dead -> "失效"
                    path.pressed -> "受压"
                    path.active -> "活跃"
                    else -> "待命"
                }
            val stateColor =
                when {
                    path.dead -> palette.danger
                    path.pressed -> palette.warning
                    path.active -> palette.connected
                    else -> MaterialTheme.colorScheme.onSurfaceVariant
                }
            Row(
                modifier =
                    Modifier
                        .fillMaxWidth()
                        .background(
                            MaterialTheme.colorScheme.surfaceContainer,
                            RoundedCornerShape(TsubasaXRadius.Badge),
                        ).padding(horizontal = TsubasaXSpacing.Sm, vertical = 6.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "路径 #${path.id} · $stateLabel",
                    style = MaterialTheme.typography.bodySmall,
                    color = stateColor,
                    fontWeight = FontWeight.Medium,
                )
                Text(
                    text =
                        String.format(
                            Locale.US,
                            "RTT %.0f ms · 丢包 %s · 收/发 %d/%d",
                            path.rttMs.coerceAtLeast(0.0),
                            TrafficFormatter.formatLossPercent(path.lossRate),
                            path.received,
                            path.sent,
                        ),
                    style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

@Composable
private fun HopsBreakdownList(hops: List<HopTelemetry>) {
    Column(verticalArrangement = Arrangement.spacedBy(6.dp)) {
        Text(
            text = "中继链拓扑",
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.SemiBold,
        )
        hops.forEach { hop ->
            Row(
                modifier =
                    Modifier
                        .fillMaxWidth()
                        .background(
                            MaterialTheme.colorScheme.surfaceContainer,
                            RoundedCornerShape(TsubasaXRadius.Badge),
                        ).padding(horizontal = TsubasaXSpacing.Sm, vertical = 6.dp),
                horizontalArrangement = Arrangement.SpaceBetween,
                verticalAlignment = Alignment.CenterVertically,
            ) {
                Text(
                    text = "第 ${hop.hop} 跳",
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.Medium,
                )
                Text(
                    text =
                        String.format(
                            Locale.US,
                            "minRTT %.0f ms · 丢包 %s · %s · 窗口 %d..%d",
                            hop.minRttMs.coerceAtLeast(0.0),
                            TrafficFormatter.formatLossPercent(hop.lossRate),
                            TrafficFormatter.formatMbps(hop.btlBwMbps),
                            hop.windowLo,
                            hop.windowHi,
                        ),
                    style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
            }
        }
    }
}

internal fun computeWeightedActiveLoss(outbound: OutboundTelemetry): Double {
    val activePaths = outbound.paths.filter { it.active && !it.dead }
    if (activePaths.isEmpty()) return outbound.lossRate
    var totalSent = 0L
    var weightedSum = 0.0
    for (path in activePaths) {
        val weight = path.sent.coerceAtLeast(1L)
        totalSent += weight
        weightedSum += path.lossRate * weight
    }
    return if (totalSent > 0L) weightedSum / totalSent else outbound.lossRate
}
