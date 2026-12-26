package io.github.shiyang1026.tsubasax.apps

import android.content.pm.ApplicationInfo
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

class InstalledAppFilterTest {
    private val sampleApps =
        listOf(
            InstalledAppItem("com.example.zeta", "Zeta", isSystemApp = false, isSelfApp = false),
            InstalledAppItem("com.android.systemui", "System UI", isSystemApp = true, isSelfApp = false),
            InstalledAppItem("io.github.shiyang1026.tsubasax", "TsubasaX", isSystemApp = false, isSelfApp = true),
            InstalledAppItem("com.example.alpha", "Alpha", isSystemApp = false, isSelfApp = false),
            InstalledAppItem("com.android.settings", "Settings", isSystemApp = true, isSelfApp = false),
        )

    @Test
    fun hidesUnselectedSystemAppsByDefaultAndPinsSelfAndSelectedFirst() {
        val result =
            InstalledAppFilter.filterAndSort(
                apps = sampleApps,
                query = "",
                showSystemApps = false,
                selectedPackages = setOf("com.example.zeta", "com.android.settings"),
            )

        assertEquals(
            listOf(
                "io.github.shiyang1026.tsubasax",
                "com.android.settings",
                "com.example.zeta",
                "com.example.alpha",
            ),
            result.map { it.packageName },
        )
        assertFalse(result.any { it.packageName == "com.android.systemui" })
    }

    @Test
    fun filtersByLabelOrPackageCaseInsensitively() {
        val byPackage =
            InstalledAppFilter.filterAndSort(
                apps = sampleApps,
                query = "SYSTEMUI",
                showSystemApps = true,
                selectedPackages = emptySet(),
            )
        assertEquals(listOf("com.android.systemui"), byPackage.map { it.packageName })

        val byLabel =
            InstalledAppFilter.filterAndSort(
                apps = sampleApps,
                query = "alpha",
                showSystemApps = false,
                selectedPackages = emptySet(),
            )
        assertEquals(listOf("com.example.alpha"), byLabel.map { it.packageName })
        assertTrue(byLabel.none { it.isSystemApp })
    }

    @Test
    fun classifiesUpdatedSystemComponentsWithoutLauncherAsSystemApps() {
        val updatedSystemFlags = ApplicationInfo.FLAG_SYSTEM or ApplicationInfo.FLAG_UPDATED_SYSTEM_APP
        assertTrue(InstalledAppFilter.classifyIsSystemComponent(ApplicationInfo.FLAG_SYSTEM, hasLaunchIntent = true))
        assertTrue(InstalledAppFilter.classifyIsSystemComponent(updatedSystemFlags, hasLaunchIntent = false))
        assertFalse(InstalledAppFilter.classifyIsSystemComponent(updatedSystemFlags, hasLaunchIntent = true))
        assertFalse(InstalledAppFilter.classifyIsSystemComponent(0, hasLaunchIntent = false))
    }
}
