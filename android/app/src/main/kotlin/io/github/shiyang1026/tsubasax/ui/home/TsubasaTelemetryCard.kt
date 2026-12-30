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
import androidx.compose.runtime.remember
import androidx.compose.runtime.saveable.rememberSaveable
import androidx.compose.runtime.setValue
import androidx.compose.ui.Alignment
import androidx.compose.ui.Modifier
import androidx.compose.ui.draw.clip
import androidx.compose.ui.res.stringResource
import androidx.compose.ui.text.font.FontFamily
import androidx.compose.ui.text.font.FontWeight
import androidx.compose.ui.unit.dp
import io.github.shiyang1026.tsubasax.R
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
        title = stringResource(R.string.telemetry_title),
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
            .uppercase(Locale.ROOT)

    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Column(modifier = Modifier.weight(1f)) {
                Text(
                    text = outbound.tag.ifBlank { stringResource(R.string.telemetry_default_channel) },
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
                label =
                    if (outbound.fallbackActive) {
                        stringResource(R.string.telemetry_fallback_pill, transportLabel)
                    } else {
                        transportLabel
                    },
                icon = if (outbound.fallbackActive) Icons.Filled.Warning else Icons.Filled.Shield,
                tint = if (outbound.fallbackActive) palette.warning else palette.connected,
            )
        }

        TelemetryMetricGrid(outbound = outbound)

        if (outbound.lookCutSites.isNotEmpty()) {
            val normalizedCutSites = remember(outbound.lookCutSites) { normalizeLookCutSites(outbound.lookCutSites) }
            if (normalizedCutSites.isNotEmpty()) {
                val sitesSummary = remember(normalizedCutSites) { normalizedCutSites.joinToString(", ") }
                LookCutSitesNotice(
                    siteCount = normalizedCutSites.size,
                    sitesSummary = sitesSummary,
                )
            }
        }

        if (outbound.scoreAvailable || outbound.scorecard.isNotBlank()) {
            ScorecardSection(outbound = outbound)
        }

        if (outbound.paths.isNotEmpty() || outbound.hops.isNotEmpty()) {
            PathsAndHopsExpandableSection(
                outbound = outbound,
                expanded = expanded,
                onToggle = { expanded = !expanded },
            )
        }
    }
}

@Composable
private fun PathsAndHopsExpandableSection(
    outbound: OutboundTelemetry,
    expanded: Boolean,
    onToggle: () -> Unit,
) {
    Row(
        modifier =
            Modifier
                .fillMaxWidth()
                .heightIn(min = 48.dp)
                .clip(RoundedCornerShape(TsubasaXRadius.Sm))
                .clickable(onClick = onToggle)
                .padding(horizontal = TsubasaXSpacing.Sm),
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.SpaceBetween,
    ) {
        Text(
            text = stringResource(R.string.telemetry_paths_hops_toggle, outbound.paths.size, outbound.hops.size),
            style = MaterialTheme.typography.labelLarge,
            color = MaterialTheme.colorScheme.primary,
        )
        Icon(
            imageVector = if (expanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
            contentDescription =
                stringResource(
                    if (expanded) R.string.telemetry_cd_collapse_paths else R.string.telemetry_cd_expand_paths,
                ),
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

@Composable
private fun TelemetryMetricGrid(outbound: OutboundTelemetry) {
    val weightedLoss = computeWeightedActiveLoss(outbound)
    val fecState = stringResource(if (outbound.fecEnabled) R.string.telemetry_fec_on else R.string.telemetry_fec_off)
    val harqState =
        stringResource(if (outbound.harqEnabled) R.string.telemetry_harq_on else R.string.telemetry_harq_off)
    val fecDetail =
        if (outbound.fecEnabled) {
            " (${stringResource(R.string.telemetry_fec_recovered, outbound.fecRecovered, outbound.fecDelivered)})"
        } else {
            ""
        }
    val fecSummary = "$fecState / $harqState$fecDetail"
    val metaLine =
        stringResource(
            R.string.telemetry_meta_summary,
            outbound.fallbackCount,
            outbound.http3DowngradeCount,
            outbound.openStreams,
            outbound.maxWire,
        )

    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm)) {
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            MetricTile(
                label = stringResource(R.string.telemetry_metric_loss),
                value = TrafficFormatter.formatLossPercent(weightedLoss),
                modifier = Modifier.weight(1f),
            )
            MetricTile(
                label = stringResource(R.string.telemetry_metric_bw),
                value = TrafficFormatter.formatMbps(outbound.btlBwMbps),
                modifier = Modifier.weight(1f),
            )
            MetricTile(
                label = stringResource(R.string.telemetry_metric_rtt),
                value = String.format(Locale.ROOT, "%.0f ms", outbound.rttMs.coerceAtLeast(0.0)),
                modifier = Modifier.weight(1f),
            )
        }
        Row(
            modifier = Modifier.fillMaxWidth(),
            horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
        ) {
            MetricTile(
                label = stringResource(R.string.telemetry_metric_window),
                value = "${outbound.windowLo} .. ${outbound.windowHi}",
                modifier = Modifier.weight(1f),
            )
            MetricTile(
                label = stringResource(R.string.telemetry_metric_fec),
                value = fecSummary,
                modifier = Modifier.weight(2f),
            )
        }
        Text(
            text = metaLine,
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
            text = stringResource(R.string.telemetry_paths_title),
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.SemiBold,
        )
        paths.forEach { path ->
            val stateLabel =
                stringResource(
                    when {
                        path.dead -> R.string.telemetry_path_dead
                        path.pressed -> R.string.telemetry_path_pressed
                        path.active -> R.string.telemetry_path_active
                        else -> R.string.telemetry_path_standby
                    },
                )
            val stateColor =
                when {
                    path.dead -> palette.danger
                    path.pressed -> palette.warning
                    path.active -> palette.connected
                    else -> MaterialTheme.colorScheme.onSurfaceVariant
                }
            val rttFormatted = String.format(Locale.ROOT, "%.0f", path.rttMs.coerceAtLeast(0.0))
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
                    text = stringResource(R.string.telemetry_path_label, path.id, stateLabel),
                    style = MaterialTheme.typography.bodySmall,
                    color = stateColor,
                    fontWeight = FontWeight.Medium,
                )
                Text(
                    text =
                        stringResource(
                            R.string.telemetry_path_metrics,
                            rttFormatted,
                            formatPathLossSummary(path),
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
            text = stringResource(R.string.telemetry_hops_title),
            style = MaterialTheme.typography.labelMedium,
            fontWeight = FontWeight.SemiBold,
        )
        hops.forEach { hop ->
            val minRttFormatted = String.format(Locale.ROOT, "%.0f", hop.minRttMs.coerceAtLeast(0.0))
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
                    text = stringResource(R.string.telemetry_hop_label, hop.hop),
                    style = MaterialTheme.typography.bodySmall,
                    fontWeight = FontWeight.Medium,
                )
                Text(
                    text =
                        stringResource(
                            R.string.telemetry_hop_metrics,
                            minRttFormatted,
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

@Composable
private fun ScorecardSection(outbound: OutboundTelemetry) {
    var scorecardExpanded by rememberSaveable(outbound.tag, "scorecard") { mutableStateOf(false) }
    val clampedScore = outbound.scorePoints.coerceIn(0, 100)
    val scoreTier = classifyLinkScore(clampedScore)
    val hasRawCard = outbound.scorecard.isNotBlank()

    Column(verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs)) {
        Row(
            modifier =
                Modifier
                    .fillMaxWidth()
                    .heightIn(min = 44.dp)
                    .then(
                        if (hasRawCard) {
                            Modifier.clickable { scorecardExpanded = !scorecardExpanded }
                        } else {
                            Modifier
                        },
                    ).padding(horizontal = TsubasaXSpacing.Xs, vertical = TsubasaXSpacing.Xs),
            verticalAlignment = Alignment.CenterVertically,
            horizontalArrangement = Arrangement.SpaceBetween,
        ) {
            Row(
                verticalAlignment = Alignment.CenterVertically,
                horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Sm),
            ) {
                Text(
                    text = stringResource(R.string.telemetry_score_title),
                    style = MaterialTheme.typography.labelLarge,
                    color = MaterialTheme.colorScheme.onSurfaceVariant,
                )
                if (outbound.scoreAvailable) {
                    ScoreTierSummary(score = clampedScore, tier = scoreTier)
                }
            }
            if (hasRawCard) {
                ScorecardExpandToggle(expanded = scorecardExpanded)
            }
        }

        if (hasRawCard) {
            AnimatedVisibility(visible = scorecardExpanded) {
                ScorecardRawBody(
                    scorecard = outbound.scorecard.trim(),
                    updatedAt = outbound.scorecardUpdatedAt,
                )
            }
        }
    }
}

@Composable
private fun ScoreTierSummary(
    score: Int,
    tier: LinkScoreTier,
) {
    val palette = MaterialTheme.tsubasaColors
    val scoreColor =
        when (tier) {
            LinkScoreTier.EXCELLENT -> palette.connected
            LinkScoreTier.GOOD -> palette.brand
            LinkScoreTier.FLUCTUATING -> palette.warning
            LinkScoreTier.DEGRADED -> palette.danger
        }
    val tierLabel =
        stringResource(
            when (tier) {
                LinkScoreTier.EXCELLENT -> R.string.telemetry_score_tier_excellent
                LinkScoreTier.GOOD -> R.string.telemetry_score_tier_good
                LinkScoreTier.FLUCTUATING -> R.string.telemetry_score_tier_fluctuating
                LinkScoreTier.DEGRADED -> R.string.telemetry_score_tier_degraded
            },
        )
    Text(
        text = "$score/100",
        style = MaterialTheme.typography.titleSmall.tabularNumbers(),
        fontWeight = FontWeight.SemiBold,
        color = scoreColor,
    )
    Text(
        text = tierLabel,
        style = MaterialTheme.typography.labelSmall,
        fontWeight = FontWeight.Medium,
        color = scoreColor,
        modifier =
            Modifier
                .background(
                    color = scoreColor.copy(alpha = 0.14f),
                    shape = RoundedCornerShape(TsubasaXRadius.Pill),
                ).padding(horizontal = TsubasaXSpacing.Sm, vertical = 2.dp),
    )
}

@Composable
private fun ScorecardExpandToggle(expanded: Boolean) {
    Row(
        verticalAlignment = Alignment.CenterVertically,
        horizontalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs),
    ) {
        Text(
            text =
                stringResource(
                    if (expanded) R.string.telemetry_score_collapse else R.string.telemetry_score_expand,
                ),
            style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.colorScheme.primary,
        )
        Icon(
            imageVector = if (expanded) Icons.Filled.ExpandLess else Icons.Filled.ExpandMore,
            contentDescription =
                stringResource(
                    if (expanded) R.string.telemetry_score_cd_collapse else R.string.telemetry_score_cd_expand,
                ),
            tint = MaterialTheme.colorScheme.primary,
        )
    }
}

@Composable
private fun ScorecardRawBody(
    scorecard: String,
    updatedAt: String,
) {
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .background(
                    MaterialTheme.colorScheme.surfaceContainer,
                    RoundedCornerShape(TsubasaXRadius.Sm),
                ).padding(TsubasaXSpacing.Sm),
        verticalArrangement = Arrangement.spacedBy(TsubasaXSpacing.Xs),
    ) {
        if (updatedAt.isNotBlank()) {
            Text(
                text = stringResource(R.string.telemetry_score_updated, updatedAt),
                style = MaterialTheme.typography.labelSmall.tabularNumbers(),
                color = MaterialTheme.colorScheme.onSurfaceVariant,
            )
        }
        Text(
            text = scorecard,
            style = MaterialTheme.typography.bodySmall.copy(fontFamily = FontFamily.Monospace),
            color = MaterialTheme.colorScheme.onSurface,
        )
    }
}

@Composable
private fun LookCutSitesNotice(
    siteCount: Int,
    sitesSummary: String,
) {
    Column(
        modifier =
            Modifier
                .fillMaxWidth()
                .background(
                    MaterialTheme.colorScheme.surfaceContainer,
                    RoundedCornerShape(TsubasaXRadius.Sm),
                ).padding(horizontal = TsubasaXSpacing.Sm, vertical = 6.dp),
        verticalArrangement = Arrangement.spacedBy(2.dp),
    ) {
        Text(
            text = stringResource(R.string.telemetry_look_cut_sites_title, siteCount),
            style = MaterialTheme.typography.labelMedium,
            color = MaterialTheme.tsubasaColors.warning,
            fontWeight = FontWeight.Medium,
        )
        Text(
            text = sitesSummary,
            style = MaterialTheme.typography.bodySmall,
            color = MaterialTheme.colorScheme.onSurfaceVariant,
        )
    }
}

internal enum class LinkScoreTier {
    EXCELLENT,
    GOOD,
    FLUCTUATING,
    DEGRADED,
}

private const val SCORE_EXCELLENT_MIN = 85
private const val SCORE_GOOD_MIN = 70
private const val SCORE_FLUCTUATING_MIN = 50

internal fun classifyLinkScore(scorePoints: Int): LinkScoreTier {
    val clamped = scorePoints.coerceIn(0, 100)
    return when {
        clamped >= SCORE_EXCELLENT_MIN -> LinkScoreTier.EXCELLENT
        clamped >= SCORE_GOOD_MIN -> LinkScoreTier.GOOD
        clamped >= SCORE_FLUCTUATING_MIN -> LinkScoreTier.FLUCTUATING
        else -> LinkScoreTier.DEGRADED
    }
}

internal fun formatPathLossSummary(path: PathTelemetry): String {
    val up = if (path.known) TrafficFormatter.formatLossPercent(path.lossRate) else "--"
    val down = if (path.inKnown) TrafficFormatter.formatLossPercent(path.lossInRate) else "--"
    return "↑$up / ↓$down"
}

internal fun normalizeLookCutSites(sites: List<String>): List<String> =
    sites.map { it.trim() }.filter { it.isNotEmpty() }.distinct()

internal fun computeWeightedActiveLoss(outbound: OutboundTelemetry): Double {
    val coreOut = outbound.lossRate.takeIf { it.isFinite() && it > 0.0 } ?: 0.0
    val coreIn = outbound.lossInRate?.takeIf { it.isFinite() && it > 0.0 } ?: 0.0
    val coreLoss = maxOf(coreOut, coreIn)
    if (coreLoss > 0.0) {
        return coreLoss
    }

    val activePaths = outbound.paths.filter { it.active && !it.dead }
    if (activePaths.isEmpty()) {
        return 0.0
    }
    val weightedOut = computeDirectionalWeightedLoss(activePaths, outboundDirection = true)
    val weightedIn = computeDirectionalWeightedLoss(activePaths, outboundDirection = false)
    return maxOf(weightedOut, weightedIn)
}

private fun computeDirectionalWeightedLoss(
    activePaths: List<PathTelemetry>,
    outboundDirection: Boolean,
): Double {
    var totalWeight = 0L
    var weightedSum = 0.0
    for (path in activePaths) {
        val known = if (outboundDirection) path.known else path.inKnown
        val rate = if (outboundDirection) path.lossRate else path.lossInRate
        if (!known || !rate.isFinite()) {
            continue
        }
        val packets = if (outboundDirection) path.sent else path.received
        val weight = packets.coerceAtLeast(1L)
        totalWeight += weight
        weightedSum += rate.coerceAtLeast(0.0) * weight
    }
    return if (totalWeight > 0L) weightedSum / totalWeight else 0.0
}
