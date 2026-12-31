package io.github.shiyang1026.tsubasax.ui.viewmodel

import io.github.shiyang1026.tsubasax.data.update.AppUpdateFetchOutcome
import io.github.shiyang1026.tsubasax.data.update.AppUpdateFetcher
import io.github.shiyang1026.tsubasax.model.AppUpdateCheckState
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.launch
import kotlinx.coroutines.withContext
import kotlinx.serialization.SerializationException
import timber.log.Timber
import java.io.File
import java.io.IOException

class AppUpdateActions(
    private val scope: CoroutineScope,
    private val fetcher: AppUpdateFetcher,
    private val host: ViewModelActionHost,
    private val currentVersion: String,
    private val supportedAbis: List<String>,
    private val updatesDir: File,
    private val ioDispatcher: CoroutineDispatcher = Dispatchers.IO,
) {
    fun checkForUpdates() {
        val current = host.currentState().appUpdateState
        if (current is AppUpdateCheckState.Checking || current is AppUpdateCheckState.Downloading) return
        host.updateState { it.copy(appUpdateState = AppUpdateCheckState.Checking) }
        scope.launch {
            val nextState =
                try {
                    when (
                        val outcome =
                            withContext(ioDispatcher) {
                                fetcher.checkForUpdates(
                                    currentVersion = currentVersion,
                                    supportedAbis = supportedAbis,
                                )
                            }
                    ) {
                        is AppUpdateFetchOutcome.UpToDate ->
                            AppUpdateCheckState.UpToDate(outcome.currentVersion)
                        is AppUpdateFetchOutcome.Available ->
                            AppUpdateCheckState.Available(outcome.release)
                    }
                } catch (ex: IOException) {
                    Timber.tag(LOG_TAG).w(ex, "App update check failed")
                    AppUpdateCheckState.Error(ex.message ?: "Network error")
                } catch (ex: SerializationException) {
                    Timber.tag(LOG_TAG).w(ex, "App update payload decode failed")
                    AppUpdateCheckState.Error(ex.message ?: "Invalid response")
                }
            host.updateState { it.copy(appUpdateState = nextState) }
        }
    }

    fun downloadUpdate() {
        val available = host.currentState().appUpdateState as? AppUpdateCheckState.Available ?: return
        val release = available.release
        if (!release.canInAppInstall) return
        val expectedTotal = release.apkSizeBytes ?: 0L
        host.updateState {
            it.copy(
                appUpdateState =
                    AppUpdateCheckState.Downloading(
                        release = release,
                        downloadedBytes = 0L,
                        totalBytes = expectedTotal,
                    ),
            )
        }
        scope.launch {
            var lastReportedBytes = 0L
            val nextState =
                try {
                    val apkFile =
                        withContext(ioDispatcher) {
                            fetcher.downloadAndVerifyApk(
                                release = release,
                                updatesDir = updatesDir,
                                userAgentVersion = currentVersion,
                            ) { downloaded, total ->
                                val effectiveTotal = if (total > 0L) total else expectedTotal
                                val reachedEnd = effectiveTotal > 0L && downloaded >= effectiveTotal
                                if (downloaded - lastReportedBytes >= PROGRESS_STEP_BYTES || reachedEnd) {
                                    lastReportedBytes = downloaded
                                    host.updateState { cur ->
                                        if (cur.appUpdateState is AppUpdateCheckState.Downloading) {
                                            cur.copy(
                                                appUpdateState =
                                                    AppUpdateCheckState.Downloading(
                                                        release = release,
                                                        downloadedBytes = downloaded,
                                                        totalBytes = effectiveTotal,
                                                    ),
                                            )
                                        } else {
                                            cur
                                        }
                                    }
                                }
                            }
                        }
                    AppUpdateCheckState.ReadyToInstall(
                        release = release,
                        apkPath = apkFile.absolutePath,
                        verifiedSha256 = true,
                    )
                } catch (ex: IOException) {
                    Timber.tag(LOG_TAG).w(ex, "APK download or checksum verification failed")
                    AppUpdateCheckState.Error(ex.message ?: "Download failed")
                }
            host.updateState { it.copy(appUpdateState = nextState) }
        }
    }

    companion object {
        private const val LOG_TAG = "AppUpdateActions"
        private const val PROGRESS_STEP_BYTES = 128L * 1024
    }
}
