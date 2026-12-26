package io.github.shiyang1026.tsubasax.apps

import android.content.Context
import android.content.pm.ApplicationInfo
import android.content.pm.PackageManager
import android.graphics.Bitmap
import android.graphics.Canvas
import android.graphics.drawable.BitmapDrawable
import android.graphics.drawable.Drawable
import android.os.Build
import android.util.LruCache
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.withContext
import java.util.Locale

data class InstalledAppItem(
    val packageName: String,
    val label: String,
    val isSystemApp: Boolean,
    val isSelfApp: Boolean,
)

object InstalledAppFilter {
    fun classifyIsSystemComponent(
        flags: Int,
        hasLaunchIntent: Boolean,
    ): Boolean {
        val isSystemFlag = (flags and ApplicationInfo.FLAG_SYSTEM) != 0
        val isUpdatedSystem = (flags and ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0
        return when {
            isUpdatedSystem -> !hasLaunchIntent
            isSystemFlag -> true
            else -> false
        }
    }

    fun filterAndSort(
        apps: List<InstalledAppItem>,
        query: String,
        showSystemApps: Boolean,
        selectedPackages: Set<String>,
    ): List<InstalledAppItem> {
        val needle = query.trim().lowercase(Locale.ROOT)
        return apps
            .asSequence()
            .filter { item ->
                if (!showSystemApps && item.isSystemApp && !item.isSelfApp && item.packageName !in selectedPackages) {
                    return@filter false
                }
                if (needle.isEmpty()) {
                    true
                } else {
                    item.label.lowercase(Locale.ROOT).contains(needle) ||
                        item.packageName.lowercase(Locale.ROOT).contains(needle)
                }
            }.sortedWith(
                compareByDescending<InstalledAppItem> { it.isSelfApp }
                    .thenByDescending { it.packageName in selectedPackages }
                    .thenBy { it.label.lowercase(Locale.ROOT) }
                    .thenBy { it.packageName },
            ).toList()
    }
}

class InstalledAppRepository(
    context: Context,
) {
    private val appContext = context.applicationContext
    private val packageManager: PackageManager = appContext.packageManager
    private val selfPackageName: String = appContext.packageName

    private val iconCache = LruCache<String, Bitmap>(MAX_CACHED_ICONS)

    suspend fun loadInstalledApps(): List<InstalledAppItem> =
        withContext(Dispatchers.IO) {
            val installed = queryInstalledApplications()
            installed
                .map { info ->
                    val label =
                        try {
                            packageManager.getApplicationLabel(info).toString().ifBlank { info.packageName }
                        } catch (_: Exception) {
                            info.packageName
                        }
                    val hasLauncher =
                        if ((info.flags and ApplicationInfo.FLAG_UPDATED_SYSTEM_APP) != 0) {
                            packageManager.getLaunchIntentForPackage(info.packageName) != null
                        } else {
                            false
                        }
                    val isSystem = InstalledAppFilter.classifyIsSystemComponent(info.flags, hasLauncher)
                    InstalledAppItem(
                        packageName = info.packageName,
                        label = label,
                        isSystemApp = isSystem,
                        isSelfApp = info.packageName == selfPackageName,
                    )
                }.sortedBy { it.label.lowercase(Locale.ROOT) }
        }

    suspend fun loadIconBitmap(packageName: String): Bitmap? {
        iconCache.get(packageName)?.let { return it }
        return withContext(Dispatchers.IO) {
            val drawable =
                try {
                    packageManager.getApplicationIcon(packageName)
                } catch (_: PackageManager.NameNotFoundException) {
                    return@withContext null
                }
            val bitmap = drawableToBoundedBitmap(drawable, ICON_SIZE_PX)
            if (bitmap != null) {
                iconCache.put(packageName, bitmap)
            }
            bitmap
        }
    }

    fun clearIconCache() {
        iconCache.evictAll()
    }

    private fun queryInstalledApplications(): List<ApplicationInfo> =
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            packageManager.getInstalledApplications(PackageManager.ApplicationInfoFlags.of(0L))
        } else {
            @Suppress("DEPRECATION")
            packageManager.getInstalledApplications(0)
        }

    private fun drawableToBoundedBitmap(
        drawable: Drawable,
        targetSizePx: Int,
    ): Bitmap? {
        if (drawable is BitmapDrawable && drawable.bitmap != null) {
            val src = drawable.bitmap
            return if (src.width <= targetSizePx && src.height <= targetSizePx) {
                src
            } else {
                Bitmap.createScaledBitmap(src, targetSizePx, targetSizePx, true)
            }
        }
        val bitmap = Bitmap.createBitmap(targetSizePx, targetSizePx, Bitmap.Config.ARGB_8888)
        val canvas = Canvas(bitmap)
        drawable.setBounds(0, 0, canvas.width, canvas.height)
        drawable.draw(canvas)
        return bitmap
    }

    companion object {
        private const val ICON_SIZE_PX = 72
        private const val MAX_CACHED_ICONS = 64
    }
}
