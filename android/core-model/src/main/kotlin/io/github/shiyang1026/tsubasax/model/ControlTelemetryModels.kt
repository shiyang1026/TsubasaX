package io.github.shiyang1026.tsubasax.model

import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.json.JsonElement
import kotlinx.serialization.json.decodeFromJsonElement

@Serializable
data class StatusMemory(
    @SerialName("process_footprint")
    val processFootprint: Long = 0L,
    @SerialName("available_memory")
    val availableMemory: Long = 0L,
    @SerialName("heap_alloc")
    val heapAlloc: Long = 0L,
    @SerialName("heap_inuse")
    val heapInuse: Long = 0L,
    @SerialName("heap_idle")
    val heapIdle: Long = 0L,
    @SerialName("heap_released")
    val heapReleased: Long = 0L,
    @SerialName("num_goroutine")
    val numGoroutine: Int = 0,
)

@Serializable
data class TrafficHistorySnapshot(
    @SerialName("interval_seconds")
    val intervalSeconds: Int = 1,
    @SerialName("end_unix")
    val endUnix: Long = 0L,
    @SerialName("up")
    val up: List<Long> = emptyList(),
    @SerialName("down")
    val down: List<Long> = emptyList(),
)

@Serializable
data class StatusSnapshot(
    @SerialName("mode")
    val mode: String = "",
    @SerialName("upload_total")
    val uploadTotal: Long = 0L,
    @SerialName("download_total")
    val downloadTotal: Long = 0L,
    @SerialName("active_connections")
    val activeConnections: Int = 0,
    @SerialName("selected_default")
    val selectedDefault: String? = null,
    @SerialName("memory")
    val memory: StatusMemory = StatusMemory(),
    @SerialName("plugins")
    val plugins: Map<String, JsonElement> = emptyMap(),
    @SerialName("traffic_history")
    val trafficHistory: TrafficHistorySnapshot? = null,
) {
    private val cachedTelemetryResult: Result<TelemetryResponse?> by lazy(LazyThreadSafetyMode.PUBLICATION) {
        val raw = plugins["tsubasa"] ?: return@lazy Result.success(null)
        try {
            Result.success(TsubasaJson.codec.decodeFromJsonElement<TelemetryResponse>(raw))
        } catch (ex: SerializationException) {
            Result.failure(ex)
        }
    }

    fun decodeTsubasaTelemetry(): Result<TelemetryResponse?> = cachedTelemetryResult

    fun tsubasaTelemetry(): TelemetryResponse? = cachedTelemetryResult.getOrNull()
}

@Serializable
data class GroupInfo(
    @SerialName("tag")
    val tag: String = "",
    @SerialName("type")
    val type: String = "",
    @SerialName("display_type")
    val displayType: String = "",
    @SerialName("now")
    val now: String = "",
    @SerialName("all")
    val all: List<String> = emptyList(),
    @SerialName("udp")
    val udp: Boolean = false,
    @SerialName("strategy")
    val strategy: String? = null,
    @SerialName("delay_ms")
    val delayMs: Int = 0,
    @SerialName("delays")
    val delays: Map<String, Int> = emptyMap(),
)

@Serializable
data class GroupsSnapshot(
    @SerialName("groups")
    val groups: List<GroupInfo> = emptyList(),
)

@Serializable
data class ConnectionSnapshotItem(
    @SerialName("id")
    val id: String = "",
    @SerialName("network")
    val network: String = "",
    @SerialName("inbound")
    val inbound: String = "",
    @SerialName("host")
    val host: String = "",
    @SerialName("source_ip")
    val sourceIp: String = "",
    @SerialName("source_port")
    val sourcePort: Int = 0,
    @SerialName("destination_ip")
    val destinationIp: String = "",
    @SerialName("destination_port")
    val destinationPort: Int = 0,
    @SerialName("upload")
    val upload: Long = 0L,
    @SerialName("download")
    val download: Long = 0L,
    @SerialName("start")
    val start: String = "",
    @SerialName("chains")
    val chains: List<String> = emptyList(),
    @SerialName("rule")
    val rule: String = "",
    @SerialName("process")
    val process: String = "",
    @SerialName("process_name")
    val processName: String = "",
) {
    fun resolvedProcessName(): String = process.trim().ifEmpty { processName.trim() }
}

@Serializable
data class ConnectionsSnapshot(
    @SerialName("upload_total")
    val uploadTotal: Long = 0L,
    @SerialName("download_total")
    val downloadTotal: Long = 0L,
    @SerialName("total_count")
    val totalCount: Int = 0,
    @SerialName("truncated")
    val truncated: Boolean = false,
    @SerialName("connections")
    val connections: List<ConnectionSnapshotItem> = emptyList(),
)

@Serializable
data class ConnectionRuleMatcher(
    @SerialName("kind")
    val kind: String? = null,
    @SerialName("pattern")
    val pattern: String? = null,
    @SerialName("domain")
    val domain: List<String> = emptyList(),
    @SerialName("domain_suffix")
    val domainSuffix: List<String> = emptyList(),
    @SerialName("domain_keyword")
    val domainKeyword: List<String> = emptyList(),
    @SerialName("domain_regex")
    val domainRegex: List<String> = emptyList(),
    @SerialName("ip_cidr")
    val ipCidr: List<String> = emptyList(),
    @SerialName("process_name")
    val processName: List<String> = emptyList(),
)

@Serializable
data class CloseConnectionsResult(
    @SerialName("closed")
    val closed: Int = 0,
    @SerialName("closed_ids")
    val closedIds: List<String> = emptyList(),
)

@Serializable
data class RuleTryResult(
    @SerialName("domain")
    val domain: String = "",
    @SerialName("ip")
    val ip: String = "",
    @SerialName("port")
    val port: Int = 0,
    @SerialName("network")
    val network: String = "",
    @SerialName("mode")
    val mode: String = "",
    @SerialName("matched")
    val matched: Boolean = false,
    @SerialName("rule_index")
    val ruleIndex: Int = -1,
    @SerialName("rule")
    val rule: String = "",
    @SerialName("action")
    val action: String = "",
    @SerialName("outbound")
    val outbound: String = "",
    @SerialName("resolved_outbound")
    val resolvedOutbound: String = "",
    @SerialName("chain")
    val chain: List<String> = emptyList(),
    @SerialName("dns_server")
    val dnsServer: String? = null,
    @SerialName("dns_rule")
    val dnsRule: String? = null,
    @SerialName("dns_action")
    val dnsAction: String? = null,
)

@Serializable
data class DnsDecisionRecord(
    @SerialName("id")
    val id: Long = 0L,
    @SerialName("timestamp")
    val timestamp: String = "",
    @SerialName("domain")
    val domain: String = "",
    @SerialName("query_type")
    val queryType: String = "",
    @SerialName("server")
    val server: String = "",
    @SerialName("server_type")
    val serverType: String = "",
    @SerialName("rcode")
    val rcode: String = "",
    @SerialName("answers")
    val answers: List<String> = emptyList(),
    @SerialName("is_fakeip")
    val isFakeIp: Boolean = false,
    @SerialName("latency_ms")
    val latencyMs: Long = 0L,
    @SerialName("error")
    val error: String? = null,
    @SerialName("matched_rule")
    val matchedRule: String = "",
    @SerialName("action")
    val action: String = "",
    @SerialName("outbound")
    val outbound: String = "",
    @SerialName("resolved_outbound")
    val resolvedOutbound: String = "",
)

@Serializable
data class DnsDecisionsSnapshot(
    @SerialName("capacity")
    val capacity: Int = 0,
    @SerialName("count")
    val count: Int = 0,
    @SerialName("low_memory")
    val lowMemory: Boolean = false,
    @SerialName("decisions")
    val decisions: List<DnsDecisionRecord> = emptyList(),
)

@Serializable
data class PathTelemetry(
    @SerialName("id")
    val id: Int = 0,
    @SerialName("active")
    val active: Boolean = false,
    @SerialName("dead")
    val dead: Boolean = false,
    @SerialName("rtt_ms")
    val rttMs: Double = 0.0,
    @SerialName("loss_rate")
    val lossRate: Double = 0.0,
    @SerialName("known")
    val known: Boolean = false,
    @SerialName("loss_in_rate")
    val lossInRate: Double = 0.0,
    @SerialName("in_known")
    val inKnown: Boolean = false,
    @SerialName("pressed")
    val pressed: Boolean = false,
    @SerialName("sent")
    val sent: Long = 0L,
    @SerialName("received")
    val received: Long = 0L,
)

@Serializable
data class HopTelemetry(
    @SerialName("hop")
    val hop: Int = 0,
    @SerialName("min_rtt_ms")
    val minRttMs: Double = 0.0,
    @SerialName("loss_rate")
    val lossRate: Double = 0.0,
    @SerialName("btlbw_mbps")
    val btlBwMbps: Double = 0.0,
    @SerialName("window_lo")
    val windowLo: Int = 0,
    @SerialName("window_hi")
    val windowHi: Int = 0,
)

@Serializable
data class OutboundTelemetry(
    @SerialName("tag")
    val tag: String = "",
    @SerialName("channel_mode")
    val channelMode: String = "",
    @SerialName("transport")
    val transport: String = "",
    @SerialName("active_transport")
    val activeTransport: String = "",
    @SerialName("quiesced")
    val quiesced: Boolean = false,
    @SerialName("active_connections")
    val activeConnections: Long = 0L,
    @SerialName("open_streams")
    val openStreams: Int = 0,
    @SerialName("streams_available")
    val streamsAvailable: Boolean = false,
    @SerialName("datagrams_available")
    val datagramsAvailable: Boolean = false,
    @SerialName("rtt_ms")
    val rttMs: Double = 0.0,
    @SerialName("min_rtt_ms")
    val minRttMs: Double = 0.0,
    @SerialName("btlbw_mbps")
    val btlBwMbps: Double = 0.0,
    @SerialName("loss_rate")
    val lossRate: Double = 0.0,
    @SerialName("loss_in_rate")
    val lossInRate: Double? = null,
    @SerialName("fec_enabled")
    val fecEnabled: Boolean = false,
    @SerialName("harq_enabled")
    val harqEnabled: Boolean = false,
    @SerialName("fec_delivered")
    val fecDelivered: Long = 0L,
    @SerialName("fec_recovered")
    val fecRecovered: Long = 0L,
    @SerialName("fec_repair_rate")
    val fecRepairRate: Double = 0.0,
    @SerialName("max_wire")
    val maxWire: Int = 0,
    @SerialName("window_lo")
    val windowLo: Int = 0,
    @SerialName("window_hi")
    val windowHi: Int = 0,
    @SerialName("bytes_up")
    val bytesUp: Long = 0L,
    @SerialName("bytes_down")
    val bytesDown: Long = 0L,
    @SerialName("secured")
    val secured: Boolean = false,
    @SerialName("active_server")
    val activeServer: String = "",
    @SerialName("quiesce_count")
    val quiesceCount: Long = 0L,
    @SerialName("fallback_count")
    val fallbackCount: Long = 0L,
    @SerialName("fallback_active")
    val fallbackActive: Boolean = false,
    @SerialName("http3_downgrade_count")
    val http3DowngradeCount: Long = 0L,
    @SerialName("score_points")
    val scorePoints: Int = 0,
    @SerialName("score_available")
    val scoreAvailable: Boolean = false,
    @SerialName("scorecard")
    val scorecard: String = "",
    @SerialName("scorecard_updated_at")
    val scorecardUpdatedAt: String = "",
    @SerialName("look_cut_sites")
    val lookCutSites: List<String> = emptyList(),
    @SerialName("paths")
    val paths: List<PathTelemetry> = emptyList(),
    @SerialName("hops")
    val hops: List<HopTelemetry> = emptyList(),
)

@Serializable
data class TelemetryResponse(
    @SerialName("outbounds")
    val outbounds: List<OutboundTelemetry> = emptyList(),
)
