package io.github.shiyang1026.tsubasax.data.storage

import com.google.crypto.tink.KeyTemplates
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.streamingaead.StreamingAeadConfig
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.AppNodeInput
import io.github.shiyang1026.tsubasax.model.SubscriptionProfile
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.cancel
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Rule
import org.junit.Test
import org.junit.rules.TemporaryFolder

class SecureConfigStoreTest {
    @get:Rule
    val tempFolder = TemporaryFolder()

    private fun newKeyset(): KeysetHandle {
        StreamingAeadConfig.register()
        return KeysetHandle.generateNew(KeyTemplates.get("AES256_GCM_HKDF_4KB"))
    }

    @Test
    fun persistsEncryptedBytesWithoutPlaintextLeakAndReloadsAcrossRestarts() =
        runTest {
            val dir = tempFolder.newFolder("secure-store")
            val keyset = newKeyset()
            val scope1 = CoroutineScope(SupervisorJob() + Dispatchers.IO)

            val store1 =
                SecureConfigStore(
                    storageDir = dir,
                    cryptoProvider = TinkInMemoryCryptoStreamProvider(keyset),
                    scope = scope1,
                )

            val sampleConfig =
                AppConfig(
                    outboundMode = "global",
                    manualNodes =
                        listOf(
                            AppNodeInput(
                                name = "tokyo-edge",
                                server = "198.51.100.20:443",
                                password = "SUPER_SECRET_PASSWORD_999",
                                psk = "deadbeefcafebabe00112233",
                            ),
                        ),
                    subscriptions =
                        listOf(
                            SubscriptionProfile(
                                id = "s1",
                                name = "Main",
                                url = "https://sub.example.com/sub/SECRET_TOKEN_XYZ",
                            ),
                        ),
                )

            store1.replace(sampleConfig)
            assertTrue(store1.primaryFile.isFile)
            assertTrue(store1.lastGoodFile.isFile)

            val primaryRaw = store1.primaryFile.readBytes().decodeToString()
            val lastGoodRaw = store1.lastGoodFile.readBytes().decodeToString()
            assertFalse(primaryRaw.contains("SUPER_SECRET_PASSWORD_999"))
            assertFalse(primaryRaw.contains("deadbeefcafebabe00112233"))
            assertFalse(primaryRaw.contains("SECRET_TOKEN_XYZ"))
            assertFalse(lastGoodRaw.contains("SUPER_SECRET_PASSWORD_999"))
            scope1.cancel()

            val scope2 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val store2 =
                SecureConfigStore(
                    storageDir = dir,
                    cryptoProvider = TinkInMemoryCryptoStreamProvider(keyset),
                    scope = scope2,
                )
            val loaded = store2.current()
            assertEquals("global", loaded.outboundMode)
            assertEquals("tokyo-edge", loaded.manualNodes.single().name)
            assertEquals("SUPER_SECRET_PASSWORD_999", loaded.manualNodes.single().password)
            scope2.cancel()
        }

    @Test
    fun recoversFromLastGoodWhenPrimaryFileCorrupted() =
        runTest {
            val dir = tempFolder.newFolder("secure-recovery")
            val keyset = newKeyset()

            val scope1 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val store1 =
                SecureConfigStore(
                    storageDir = dir,
                    cryptoProvider = TinkInMemoryCryptoStreamProvider(keyset),
                    scope = scope1,
                )
            store1.replace(
                AppConfig(
                    outboundMode = "direct",
                    manualNodes = listOf(AppNodeInput(name = "backup-node", server = "198.51.100.3:443")),
                ),
            )
            val primaryFile = store1.primaryFile
            scope1.cancel()

            val corrupted = primaryFile.readBytes()
            corrupted[corrupted.lastIndex] = (corrupted[corrupted.lastIndex].toInt() xor 0xFF).toByte()
            primaryFile.writeBytes(corrupted)

            val scope2 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val store2 =
                SecureConfigStore(
                    storageDir = dir,
                    cryptoProvider = TinkInMemoryCryptoStreamProvider(keyset),
                    scope = scope2,
                )
            val recovered = store2.current()
            assertEquals("direct", recovered.outboundMode)
            assertEquals("backup-node", recovered.manualNodes.single().name)
            val event = store2.lastRecoveryEvent.value
            assertNotNull(event)
            assertEquals(ConfigRecoveryReason.RESTORED_FROM_LAST_GOOD, event!!.reason)
            scope2.cancel()
        }

    @Test
    fun recoversFromLastGoodWhenPrimaryFileTruncatedToZeroBytes() =
        runTest {
            val dir = tempFolder.newFolder("secure-empty-recovery")
            val keyset = newKeyset()

            val scope1 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val store1 =
                SecureConfigStore(
                    storageDir = dir,
                    cryptoProvider = TinkInMemoryCryptoStreamProvider(keyset),
                    scope = scope1,
                )
            store1.replace(
                AppConfig(
                    outboundMode = "global",
                    manualNodes = listOf(AppNodeInput(name = "surviving-node", server = "198.51.100.4:443")),
                ),
            )
            val primaryFile = store1.primaryFile
            scope1.cancel()

            primaryFile.writeBytes(ByteArray(0))

            val scope2 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val store2 =
                SecureConfigStore(
                    storageDir = dir,
                    cryptoProvider = TinkInMemoryCryptoStreamProvider(keyset),
                    scope = scope2,
                )
            val recovered = store2.current()
            assertEquals("global", recovered.outboundMode)
            assertEquals("surviving-node", recovered.manualNodes.single().name)
            assertEquals(ConfigRecoveryReason.RESTORED_FROM_LAST_GOOD, store2.lastRecoveryEvent.value?.reason)
            scope2.cancel()
        }

    @Test
    fun resetsToDefaultWhenBothPrimaryAndLastGoodCorrupted() =
        runTest {
            val dir = tempFolder.newFolder("secure-double-corrupt")
            val keyset = newKeyset()

            val scope1 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val store1 =
                SecureConfigStore(
                    storageDir = dir,
                    cryptoProvider = TinkInMemoryCryptoStreamProvider(keyset),
                    scope = scope1,
                )
            store1.replace(AppConfig(outboundMode = "global"))
            val primaryFile = store1.primaryFile
            val lastGoodFile = store1.lastGoodFile
            scope1.cancel()

            primaryFile.writeBytes("corrupted-primary".toByteArray())
            lastGoodFile.writeBytes("corrupted-backup".toByteArray())

            val scope2 = CoroutineScope(SupervisorJob() + Dispatchers.IO)
            val store2 =
                SecureConfigStore(
                    storageDir = dir,
                    cryptoProvider = TinkInMemoryCryptoStreamProvider(keyset),
                    scope = scope2,
                )
            val reset = store2.current()
            assertEquals(AppConfig(), reset)
            assertEquals(ConfigRecoveryReason.RESET_TO_DEFAULT, store2.lastRecoveryEvent.value?.reason)
            scope2.cancel()
        }
}
