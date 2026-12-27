package io.github.shiyang1026.tsubasax.model

import java.util.Locale

enum class ConnectionGroupKind {
    PROCESS,
    HOST,
    OTHER,
}

data class ConnectionGroupSummary(
    val key: String,
    val displayName: String,
    val kind: ConnectionGroupKind,
    val connectionCount: Int,
    val totalUpload: Long,
    val totalDownload: Long,
    val primaryRule: String,
    val primaryOutbound: String,
    val connectionIds: List<String>,
    val connections: List<ConnectionSnapshotItem>,
) {
    val totalBytes: Long
        get() = totalUpload + totalDownload
}

object ConnectionGrouper {
    const val UNKNOWN_GROUP_LABEL = "系统/其他"
    const val DEFAULT_RULE_LABEL = "默认规则"
    const val UNKNOWN_OUTBOUND_LABEL = "未知出口"

    fun resolveGroupIdentity(item: ConnectionSnapshotItem): Pair<String, ConnectionGroupKind> {
        val processName = normalizeProcessLabel(item.resolvedProcessName())
        if (processName.isNotEmpty()) {
            return processName to ConnectionGroupKind.PROCESS
        }
        val host = item.host.trim().trimEnd('.')
        if (host.isNotEmpty()) {
            return host to ConnectionGroupKind.HOST
        }
        val destinationIp = item.destinationIp.trim()
        if (destinationIp.isNotEmpty()) {
            return destinationIp to ConnectionGroupKind.HOST
        }
        return UNKNOWN_GROUP_LABEL to ConnectionGroupKind.OTHER
    }

    fun groupConnections(connections: List<ConnectionSnapshotItem>): List<ConnectionGroupSummary> {
        if (connections.isEmpty()) return emptyList()

        val buckets = LinkedHashMap<String, MutableGroupBucket>()
        for (item in connections) {
            val (displayName, kind) = resolveGroupIdentity(item)
            val normalizedKey = "${kind.name}:${displayName.lowercase(Locale.ROOT)}"
            val bucket =
                buckets.getOrPut(normalizedKey) {
                    MutableGroupBucket(
                        key = normalizedKey,
                        displayName = displayName,
                        kind = kind,
                    )
                }
            bucket.items.add(item)
        }

        return buckets.values
            .map { buildSummary(it) }
            .sortedWith(groupSummaryComparator)
    }

    private fun buildSummary(bucket: MutableGroupBucket): ConnectionGroupSummary {
        val orderedConnections = bucket.items.sortedWith(connectionItemComparator)
        var totalUpload = 0L
        var totalDownload = 0L
        val ruleStats = LinkedHashMap<String, LabelStats>()
        val outboundStats = LinkedHashMap<String, LabelStats>()
        val ids = ArrayList<String>(orderedConnections.size)

        for (conn in orderedConnections) {
            val upload = conn.upload.coerceAtLeast(0L)
            val download = conn.download.coerceAtLeast(0L)
            val bytes = upload + download
            totalUpload += upload
            totalDownload += download
            if (conn.id.isNotBlank()) {
                ids.add(conn.id)
            }
            val ruleLabel = conn.rule.trim().ifEmpty { DEFAULT_RULE_LABEL }
            recordLabelStat(ruleStats, ruleLabel, bytes)

            val outboundLabel = extractPrimaryOutbound(conn.chains)
            recordLabelStat(outboundStats, outboundLabel, bytes)
        }

        return ConnectionGroupSummary(
            key = bucket.key,
            displayName = bucket.displayName,
            kind = bucket.kind,
            connectionCount = orderedConnections.size,
            totalUpload = totalUpload,
            totalDownload = totalDownload,
            primaryRule = pickTopLabel(ruleStats, DEFAULT_RULE_LABEL),
            primaryOutbound = pickTopLabel(outboundStats, UNKNOWN_OUTBOUND_LABEL),
            connectionIds = ids,
            connections = orderedConnections,
        )
    }

    private fun normalizeProcessLabel(raw: String): String {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return ""
        val lastSlash = maxOf(trimmed.lastIndexOf('/'), trimmed.lastIndexOf('\\'))
        val candidate =
            if (lastSlash >= 0 && lastSlash + 1 < trimmed.length) {
                trimmed.substring(lastSlash + 1)
            } else {
                trimmed
            }
        return candidate.trim()
    }

    private fun extractPrimaryOutbound(chains: List<String>): String {
        val firstNonBlank = chains.firstOrNull { it.isNotBlank() }?.trim() ?: return UNKNOWN_OUTBOUND_LABEL
        val syntheticSep = firstNonBlank.indexOf("::")
        return if (syntheticSep > 0) firstNonBlank.substring(0, syntheticSep) else firstNonBlank
    }

    private fun recordLabelStat(
        stats: MutableMap<String, LabelStats>,
        label: String,
        bytes: Long,
    ) {
        val current = stats[label]
        if (current == null) {
            stats[label] = LabelStats(count = 1, bytes = bytes)
        } else {
            current.count += 1
            current.bytes += bytes
        }
    }

    private fun pickTopLabel(
        stats: Map<String, LabelStats>,
        fallback: String,
    ): String {
        var bestLabel = fallback
        var bestCount = -1
        var bestBytes = -1L
        for ((label, stat) in stats) {
            if (isBetterLabel(label, stat, bestLabel, bestCount, bestBytes)) {
                bestLabel = label
                bestCount = stat.count
                bestBytes = stat.bytes
            }
        }
        return bestLabel
    }

    private fun isBetterLabel(
        label: String,
        stat: LabelStats,
        bestLabel: String,
        bestCount: Int,
        bestBytes: Long,
    ): Boolean {
        if (stat.count != bestCount) return stat.count > bestCount
        if (stat.bytes != bestBytes) return stat.bytes > bestBytes
        return label.compareTo(bestLabel, ignoreCase = true) < 0
    }

    private class MutableGroupBucket(
        val key: String,
        val displayName: String,
        val kind: ConnectionGroupKind,
        val items: MutableList<ConnectionSnapshotItem> = ArrayList(),
    )

    private class LabelStats(
        var count: Int,
        var bytes: Long,
    )

    private val connectionItemComparator: Comparator<ConnectionSnapshotItem> =
        compareByDescending<ConnectionSnapshotItem> {
            it.upload.coerceAtLeast(0L) + it.download.coerceAtLeast(0L)
        }.thenBy(String.CASE_INSENSITIVE_ORDER) { it.host }
            .thenBy { it.destinationIp }
            .thenBy { it.destinationPort }
            .thenBy { it.id }

    private val groupSummaryComparator: Comparator<ConnectionGroupSummary> =
        compareByDescending<ConnectionGroupSummary> { it.totalBytes }
            .thenByDescending { it.connectionCount }
            .thenBy { it.kind.ordinal }
            .thenBy(String.CASE_INSENSITIVE_ORDER) { it.displayName }
            .thenBy { it.key }
}
