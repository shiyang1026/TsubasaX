package io.github.shiyang1026.tsubasax.vpn

enum class MemoryReclaimAction {
    NONE,
    WARNING_AND_FREE,
    CRITICAL_AND_FREE,
}

class VpnMemoryWatermarkPolicy(
    private val warningThresholdBytes: Long = WARNING_THRESHOLD_BYTES,
    private val criticalThresholdBytes: Long = CRITICAL_THRESHOLD_BYTES,
    private val checkIntervalMs: Long = CHECK_INTERVAL_MS,
) {
    private val lock = Any()
    private var lastCheckElapsedMs: Long = Long.MIN_VALUE

    fun evaluate(
        footprintBytes: Long,
        elapsedMs: Long,
    ): MemoryReclaimAction =
        synchronized(lock) {
            if (footprintBytes <= 0L) {
                return@synchronized MemoryReclaimAction.NONE
            }
            if (lastCheckElapsedMs != Long.MIN_VALUE && elapsedMs - lastCheckElapsedMs < checkIntervalMs) {
                return@synchronized MemoryReclaimAction.NONE
            }
            lastCheckElapsedMs = elapsedMs
            when {
                footprintBytes >= criticalThresholdBytes -> MemoryReclaimAction.CRITICAL_AND_FREE
                footprintBytes >= warningThresholdBytes -> MemoryReclaimAction.WARNING_AND_FREE
                else -> MemoryReclaimAction.NONE
            }
        }

    fun reset() {
        synchronized(lock) {
            lastCheckElapsedMs = Long.MIN_VALUE
        }
    }

    companion object {
        const val WARNING_THRESHOLD_BYTES = 48L * 1024 * 1024
        const val CRITICAL_THRESHOLD_BYTES = 64L * 1024 * 1024
        const val CHECK_INTERVAL_MS = 30_000L
        const val POST_START_RECLAIM_DELAY_MS = 3_000L
    }
}
