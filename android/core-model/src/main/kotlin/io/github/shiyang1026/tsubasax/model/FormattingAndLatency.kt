package io.github.shiyang1026.tsubasax.model

import java.util.Locale

enum class LatencyTier {
    GOOD,
    MODERATE,
    HIGH,
    TIMEOUT,
    UNTESTED,
}

object LatencyClassifier {
    const val GOOD_MAX_MS = 150
    const val MODERATE_MAX_MS = 350

    fun classify(delayMs: Int?): LatencyTier =
        when {
            delayMs == null -> LatencyTier.UNTESTED
            delayMs <= 0 -> LatencyTier.TIMEOUT
            delayMs <= GOOD_MAX_MS -> LatencyTier.GOOD
            delayMs <= MODERATE_MAX_MS -> LatencyTier.MODERATE
            else -> LatencyTier.HIGH
        }
}

object TrafficFormatter {
    private val byteUnits = arrayOf("B", "KiB", "MiB", "GiB", "TiB")
    private const val KIB = 1024.0
    private const val SECONDS_PER_MINUTE = 60L
    private const val SECONDS_PER_HOUR = 3600L
    private const val SECONDS_PER_DAY = 86400L

    fun formatBytes(bytes: Long): String {
        val safe = bytes.coerceAtLeast(0L)
        if (safe < KIB.toLong()) {
            return "$safe B"
        }
        var value = safe.toDouble()
        var unitIdx = 0
        while (value >= KIB && unitIdx < byteUnits.lastIndex) {
            value /= KIB
            unitIdx++
        }
        val pattern =
            if (value >= 100.0) {
                "%.0f %s"
            } else if (value >= 10.0) {
                "%.1f %s"
            } else {
                "%.2f %s"
            }
        return String.format(Locale.US, pattern, value, byteUnits[unitIdx])
    }

    fun formatSpeed(bytesPerSecond: Long): String = "${formatBytes(bytesPerSecond)}/s"

    fun formatDuration(totalSeconds: Long): String {
        val safe = totalSeconds.coerceAtLeast(0L)
        val days = safe / SECONDS_PER_DAY
        val hours = (safe % SECONDS_PER_DAY) / SECONDS_PER_HOUR
        val minutes = (safe % SECONDS_PER_HOUR) / SECONDS_PER_MINUTE
        val seconds = safe % SECONDS_PER_MINUTE
        return if (days > 0L) {
            String.format(Locale.US, "%dd %02d:%02d:%02d", days, hours, minutes, seconds)
        } else {
            String.format(Locale.US, "%02d:%02d:%02d", hours, minutes, seconds)
        }
    }

    fun formatLossPercent(lossRate: Double): String {
        if (!lossRate.isFinite() || lossRate <= 0.0) {
            return "0.0%"
        }
        val pct = (lossRate * 100.0).coerceIn(0.0, 100.0)
        return String.format(Locale.US, "%.1f%%", pct)
    }

    fun formatMbps(mbps: Double): String {
        if (!mbps.isFinite() || mbps <= 0.0) {
            return "0.0 Mbps"
        }
        return if (mbps >= 1000.0) {
            String.format(Locale.US, "%.2f Gbps", mbps / 1000.0)
        } else {
            String.format(Locale.US, "%.1f Mbps", mbps)
        }
    }
}
