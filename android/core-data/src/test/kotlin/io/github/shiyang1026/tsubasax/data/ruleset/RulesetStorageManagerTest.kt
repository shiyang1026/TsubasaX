package io.github.shiyang1026.tsubasax.data.ruleset

import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class RulesetStorageManagerTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    @Test
    fun rejectsInvalidTagsAndProtectsBuiltinRulesets() {
        val dir = tempFolder.newFolder("rulesets-tag")
        val manager = RulesetStorageManager(dir)

        assertFalse(manager.isValidTag(""))
        assertFalse(manager.isValidTag("../escape"))
        assertFalse(manager.isValidTag("a/b"))
        assertFalse(manager.isValidTag(".hidden"))
        assertTrue(manager.isValidTag("geosite-cn"))
        assertTrue(manager.isValidTag("custom_rules.v1"))

        val rejected = manager.replaceAtomically("../evil", byteArrayOf(1, 2, 3))
        assertTrue(rejected is RulesetReplaceResult.Rejected)

        val replaced = manager.replaceAtomically(TsubasaConstants.RULESET_GEOSITE_CN, byteArrayOf(1, 2, 3))
        assertTrue(replaced is RulesetReplaceResult.Replaced)
        assertFalse(manager.deleteCustom(TsubasaConstants.RULESET_GEOSITE_CN))
        assertTrue(manager.fileForTag(TsubasaConstants.RULESET_GEOSITE_CN).isFile)
    }

    @Test
    fun replacesAtomicallyWithPrevBackupAndRollsBackOnCorruption() {
        val dir = tempFolder.newFolder("rulesets-rollback")
        val manager = RulesetStorageManager(dir)
        val v1 = "SRS_VALID_V1".toByteArray()
        val v2 = "SRS_VALID_V2".toByteArray()

        val r1 = manager.replaceAtomically("custom-a", v1)
        assertTrue(r1 is RulesetReplaceResult.Replaced)
        assertFalse((r1 as RulesetReplaceResult.Replaced).backupCreated)

        val r2 = manager.replaceAtomically("custom-a", v2)
        assertTrue(r2 is RulesetReplaceResult.Replaced)
        assertTrue((r2 as RulesetReplaceResult.Replaced).backupCreated)
        assertArrayEquals(v2, manager.fileForTag("custom-a").readBytes())
        assertArrayEquals(v1, manager.backupFileForTag("custom-a").readBytes())

        // Corrupt the active file and verify automatic rollback.
        manager.fileForTag("custom-a").writeBytes("BROKEN".toByteArray())
        val health = manager.verifyOrRollback("custom-a") { bytes -> bytes.decodeToString().startsWith("SRS_VALID_") }
        assertEquals(RulesetHealth.ROLLED_BACK, health)
        assertArrayEquals(v1, manager.fileForTag("custom-a").readBytes())

        assertTrue(manager.deleteCustom("custom-a"))
        assertFalse(manager.fileForTag("custom-a").exists())
        assertFalse(manager.backupFileForTag("custom-a").exists())
    }

    @Test
    fun enforcesDiskQuotaWithoutDestroyingExistingFiles() {
        val dir = tempFolder.newFolder("rulesets-quota")
        val manager = RulesetStorageManager(dir, maxTotalBytes = 1024L)

        val existing = ByteArray(600) { 0x11 }
        assertTrue(manager.replaceAtomically("set-a", existing) is RulesetReplaceResult.Replaced)

        val oversized = ByteArray(700) { 0x22 }
        val rejected = manager.replaceAtomically("set-b", oversized)
        assertTrue(rejected is RulesetReplaceResult.Rejected)
        assertArrayEquals(existing, manager.fileForTag("set-a").readBytes())
        assertFalse(manager.fileForTag("set-b").exists())
        assertTrue(manager.totalSizeBytes() <= 1024L)
    }
}
