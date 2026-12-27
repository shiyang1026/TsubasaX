package io.github.shiyang1026.tsubasax.vpn

import android.content.ComponentCallbacks2
import android.content.Context
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreMemoryPressure
import io.github.shiyang1026.tsubasax.vpn.bridge.CoreSetupOptions
import java.io.File

object VpnStoragePaths {
    private const val CORE_BASE_DIR = "tsubasax-core"
    private const val CORE_WORK_DIR = "work"
    private const val CORE_TEMP_DIR = "tmp"
    private const val MESH_STATE_DIR = "mesh"
    private const val VPN_LOG_DIR = "logs-vpn"

    fun coreBaseDir(context: Context): File = File(context.noBackupFilesDir, CORE_BASE_DIR)

    fun coreWorkingDir(context: Context): File = File(coreBaseDir(context), CORE_WORK_DIR)

    fun meshStateDir(context: Context): File {
        val dir = File(coreWorkingDir(context), MESH_STATE_DIR)
        if (!dir.exists()) {
            dir.mkdirs()
        }
        // Best-effort owner-only permissions (0700) for Mesh node identity material.
        dir.setReadable(false, false)
        dir.setWritable(false, false)
        dir.setExecutable(false, false)
        dir.setReadable(true, true)
        dir.setWritable(true, true)
        dir.setExecutable(true, true)
        return dir
    }

    fun coreTempDir(context: Context): File = File(context.cacheDir, CORE_TEMP_DIR)

    fun vpnLogDir(context: Context): File = File(context.filesDir, VPN_LOG_DIR)

    fun defaultSetupOptions(context: Context): CoreSetupOptions =
        CoreSetupOptions(
            basePath = coreBaseDir(context).absolutePath,
            workingPath = coreWorkingDir(context).absolutePath,
            tempPath = coreTempDir(context).absolutePath,
            fixAndroidStack = true,
            memoryLimitBytes = CoreSetupOptions.DEFAULT_ANDROID_MEMORY_LIMIT_BYTES,
            gcPercent = CoreSetupOptions.DEFAULT_ANDROID_GC_PERCENT,
            maxProcs = CoreSetupOptions.DEFAULT_ANDROID_MAX_PROCS,
        )

    fun mainProcessSetupOptions(context: Context): CoreSetupOptions =
        CoreSetupOptions(
            basePath = coreBaseDir(context).absolutePath,
            workingPath = coreWorkingDir(context).absolutePath,
            tempPath = coreTempDir(context).absolutePath,
            fixAndroidStack = true,
            memoryLimitBytes = CoreSetupOptions.MAIN_PROCESS_MEMORY_LIMIT_BYTES,
            gcPercent = CoreSetupOptions.MAIN_PROCESS_GC_PERCENT,
            maxProcs = CoreSetupOptions.MAIN_PROCESS_MAX_PROCS,
        )
}

object VpnMemoryPressureMapper {
    @Suppress("DEPRECATION")
    fun toCorePressureLevel(trimLevel: Int): Int? =
        when (trimLevel) {
            ComponentCallbacks2.TRIM_MEMORY_RUNNING_CRITICAL,
            ComponentCallbacks2.TRIM_MEMORY_COMPLETE,
            -> CoreMemoryPressure.CRITICAL

            ComponentCallbacks2.TRIM_MEMORY_RUNNING_MODERATE,
            ComponentCallbacks2.TRIM_MEMORY_RUNNING_LOW,
            ComponentCallbacks2.TRIM_MEMORY_BACKGROUND,
            ComponentCallbacks2.TRIM_MEMORY_MODERATE,
            ComponentCallbacks2.TRIM_MEMORY_UI_HIDDEN,
            -> CoreMemoryPressure.WARNING

            else -> null
        }
}
