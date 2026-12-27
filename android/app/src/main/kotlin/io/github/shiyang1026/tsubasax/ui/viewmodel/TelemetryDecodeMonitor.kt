package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.logging.TsubasaXLogging
import io.github.shiyang1026.tsubasax.model.StatusSnapshot
import timber.log.Timber

class TelemetryDecodeMonitor {
    private var lastReportedError: String? = null

    fun inspect(status: StatusSnapshot?) {
        if (status == null) return
        val error = status.decodeTsubasaTelemetry().exceptionOrNull()
        if (error == null) {
            lastReportedError = null
            return
        }
        val safeErr = TsubasaXLogging.redactUri(error.message ?: error::class.java.simpleName)
        if (safeErr != lastReportedError) {
            lastReportedError = safeErr
            Timber.tag(LOG_TAG).w("event=telemetry_decode_failed err=%s", safeErr)
        }
    }

    companion object {
        private const val LOG_TAG = "TelemetryDecode"
    }
}
