package io.github.shiyang1026.tsubasax.ui.settings

import android.content.ActivityNotFoundException
import android.content.Context
import android.content.Intent
import android.net.Uri
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File

enum class ApkInstallLaunchResult {
    LAUNCHED_INSTALLER,
    NEEDS_UNKNOWN_SOURCES_PERMISSION,
    FILE_MISSING,
    LAUNCH_FAILED,
}

object AndroidApkInstaller {
    private const val APK_MIME_TYPE = "application/vnd.android.package-archive"

    fun launchApkInstall(
        context: Context,
        apkFile: File,
    ): ApkInstallLaunchResult {
        if (!apkFile.isFile || apkFile.length() <= 0L) {
            return ApkInstallLaunchResult.FILE_MISSING
        }
        if (!context.packageManager.canRequestPackageInstalls()) {
            return launchUnknownSourcesSettings(context)
        }
        return try {
            val authority = "${context.packageName}.fileprovider"
            val contentUri = FileProvider.getUriForFile(context, authority, apkFile)
            val installIntent =
                Intent(Intent.ACTION_VIEW).apply {
                    setDataAndType(contentUri, APK_MIME_TYPE)
                    addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION)
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            context.startActivity(installIntent)
            ApkInstallLaunchResult.LAUNCHED_INSTALLER
        } catch (_: ActivityNotFoundException) {
            ApkInstallLaunchResult.LAUNCH_FAILED
        } catch (_: IllegalArgumentException) {
            ApkInstallLaunchResult.LAUNCH_FAILED
        }
    }

    private fun launchUnknownSourcesSettings(context: Context): ApkInstallLaunchResult =
        try {
            val settingsIntent =
                Intent(
                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                    Uri.parse("package:${context.packageName}"),
                ).apply {
                    addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                }
            context.startActivity(settingsIntent)
            ApkInstallLaunchResult.NEEDS_UNKNOWN_SOURCES_PERMISSION
        } catch (_: ActivityNotFoundException) {
            ApkInstallLaunchResult.LAUNCH_FAILED
        }
}
