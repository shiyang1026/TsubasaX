package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.apps.InstalledAppItem
import io.github.shiyang1026.tsubasax.logging.TsubasaXLogEntry
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppUpdateCheckState
import io.github.shiyang1026.tsubasax.model.BackupValidationResult
import io.github.shiyang1026.tsubasax.model.ConnectionsSnapshot
import io.github.shiyang1026.tsubasax.model.DnsDecisionsSnapshot
import io.github.shiyang1026.tsubasax.model.GroupInfo
import io.github.shiyang1026.tsubasax.model.GroupsSnapshot
import io.github.shiyang1026.tsubasax.model.MeshCreateResponse
import io.github.shiyang1026.tsubasax.model.MeshRemoteServerObservation
import io.github.shiyang1026.tsubasax.model.MeshRemoteStatus
import io.github.shiyang1026.tsubasax.model.MeshServiceThing
import io.github.shiyang1026.tsubasax.model.MeshStatusResponse
import io.github.shiyang1026.tsubasax.model.RuleTryResult
import io.github.shiyang1026.tsubasax.model.RulesetRecord
import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import io.github.shiyang1026.tsubasax.model.TsubasaParsedNode
import io.github.shiyang1026.tsubasax.vpn.VpnLifecycleState
import io.github.shiyang1026.tsubasax.vpn.VpnRuntimeStatus

enum class ConnectionFilter {
    ALL,
    PROXY,
    DIRECT,
}

enum class LogLevelFilter(
    val label: String,
) {
    ALL("全部"),
    DEBUG("DEBUG"),
    INFO("INFO"),
    WARN("WARN"),
    ERROR("ERROR"),
}

data class SpeedSample(
    val uploadBytesPerSec: Long,
    val downloadBytesPerSec: Long,
)

class SpeedHistoryBuffer(
    private val capacity: Int = 60,
) {
    private val samples = ArrayDeque<SpeedSample>(capacity)
    private var lastUploadTotal: Long? = null
    private var lastDownloadTotal: Long? = null
    private var lastSampleMillis: Long? = null

    fun recordTotals(
        uploadTotal: Long,
        downloadTotal: Long,
        nowMillis: Long,
    ): SpeedSample {
        val prevUp = lastUploadTotal
        val prevDown = lastDownloadTotal
        val prevMs = lastSampleMillis
        lastUploadTotal = uploadTotal
        lastDownloadTotal = downloadTotal
        lastSampleMillis = nowMillis

        val sample =
            if (prevUp == null || prevDown == null || prevMs == null || nowMillis <= prevMs) {
                SpeedSample(0L, 0L)
            } else {
                val elapsedSec = ((nowMillis - prevMs).coerceAtLeast(200L)) / 1000.0
                val upRate = ((uploadTotal - prevUp).coerceAtLeast(0L) / elapsedSec).toLong()
                val downRate = ((downloadTotal - prevDown).coerceAtLeast(0L) / elapsedSec).toLong()
                SpeedSample(upRate, downRate)
            }
        append(sample)
        return sample
    }

    fun seedFromHistory(
        upSeries: List<Long>,
        downSeries: List<Long>,
    ): List<SpeedSample> {
        if (upSeries.isEmpty() && downSeries.isEmpty()) return snapshot()
        val count = maxOf(upSeries.size, downSeries.size)
        val start = (count - capacity).coerceAtLeast(0)
        samples.clear()
        for (i in start until count) {
            val up = upSeries.getOrElse(i) { 0L }.coerceAtLeast(0L)
            val down = downSeries.getOrElse(i) { 0L }.coerceAtLeast(0L)
            samples.addLast(SpeedSample(up, down))
        }
        return snapshot()
    }

    fun append(sample: SpeedSample) {
        while (samples.size >= capacity) {
            samples.removeFirst()
        }
        samples.addLast(sample)
    }

    fun reset() {
        samples.clear()
        lastUploadTotal = null
        lastDownloadTotal = null
        lastSampleMillis = null
    }

    fun snapshot(): List<SpeedSample> = samples.toList()
}

class ConnectionActionGuard(
    private val minIntervalMillis: Long = 800L,
    private val clockMillis: () -> Long = System::currentTimeMillis,
) {
    private var inFlight: Boolean = false
    private var lastActionMillis: Long = 0L

    fun tryAcquire(currentState: VpnLifecycleState): Boolean {
        val now = clockMillis()
        val busy =
            inFlight ||
                currentState == VpnLifecycleState.CONNECTING ||
                currentState == VpnLifecycleState.DISCONNECTING ||
                currentState == VpnLifecycleState.AUTHORIZING
        if (busy || (lastActionMillis > 0L && now - lastActionMillis < minIntervalMillis)) {
            return false
        }
        inFlight = true
        lastActionMillis = now
        return true
    }

    fun release() {
        inFlight = false
    }
}

data class PendingUriImport(
    val rawUri: String,
    val parsedNode: TsubasaParsedNode?,
    val parseError: String? = null,
)

data class PendingBackupImport(
    val rawJson: String,
    val validation: BackupValidationResult,
)

data class MeshShareCodeDisplay(
    val title: String,
    val code: String,
    val subtitle: String,
    val isServerInvite: Boolean = false,
)

data class PendingForceSwitch(
    val groupTag: String,
    val previousTarget: String,
    val target: String,
    val reason: String,
)

data class RemoteMachineSnapshot(
    val status: MeshRemoteStatus? = null,
    val groups: List<GroupInfo> = emptyList(),
    val connections: ConnectionsSnapshot? = null,
    val serverObservation: MeshRemoteServerObservation? = null,
    val isLoading: Boolean = false,
    val isSwitching: Boolean = false,
    val remoteManageDisabled: Boolean = false,
    val error: String? = null,
)

data class MainUiState(
    val configLoaded: Boolean = false,
    val config: AppConfig = AppConfig(),
    val runtimeStatus: VpnRuntimeStatus = VpnRuntimeStatus(),
    val vpnPermissionDenied: Boolean = false,
    val statusSnapshot: StatusSnapshot? = null,
    val groupsSnapshot: GroupsSnapshot = GroupsSnapshot(),
    val connectionsSnapshot: ConnectionsSnapshot = ConnectionsSnapshot(),
    val dnsDecisionsSnapshot: DnsDecisionsSnapshot = DnsDecisionsSnapshot(),
    val speedHistory: List<SpeedSample> = emptyList(),
    val currentUploadBps: Long = 0L,
    val currentDownloadBps: Long = 0L,
    val sessionDurationSeconds: Long = 0L,
    val nodeDelaysMs: Map<String, Int> = emptyMap(),
    val isTestingLatency: Boolean = false,
    val testingGroupTag: String? = null,
    val refreshingSubscriptionIds: Set<String> = emptySet(),
    val rulesetRecords: List<RulesetRecord> = emptyList(),
    val isSyncingRulesets: Boolean = false,
    val ruleTryResult: RuleTryResult? = null,
    val isTryingRule: Boolean = false,
    val logEntries: List<TsubasaXLogEntry> = emptyList(),
    val logsPaused: Boolean = false,
    val installedApps: List<InstalledAppItem> = emptyList(),
    val isLoadingApps: Boolean = false,
    val pendingUriImport: PendingUriImport? = null,
    val pendingBackupImport: PendingBackupImport? = null,
    val pendingForceSwitch: PendingForceSwitch? = null,
    val meshStatus: MeshStatusResponse? = null,
    val isMeshLoading: Boolean = false,
    val isMeshMutating: Boolean = false,
    val meshError: String? = null,
    val pendingOwnerKeyReveal: MeshCreateResponse? = null,
    val pendingShareCode: MeshShareCodeDisplay? = null,
    val nodeThingsByName: Map<String, List<MeshServiceThing>> = emptyMap(),
    val loadingThingsNode: String? = null,
    val nodeThingsError: String? = null,
    val remoteMachinesByName: Map<String, RemoteMachineSnapshot> = emptyMap(),
    val appUpdateState: AppUpdateCheckState = AppUpdateCheckState.Idle,
    val recoveryBanner: String? = null,
    val snackbarMessage: String? = null,
) {
    val hasActiveNodes: Boolean
        get() = config.allActiveNodes().isNotEmpty()

    val isMeshOnlyMode: Boolean
        get() = config.isMeshOnlyMode()

    val canStartTunnel: Boolean
        get() = config.hasActiveNodesOrMesh()

    val isTcpFallback: Boolean
        get() = statusSnapshot?.tsubasaTelemetry()?.outbounds?.any { it.fallbackActive } == true
}
