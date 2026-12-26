package io.github.shiyang1026.tsubasax.data.storage

import androidx.datastore.core.CorruptionException
import androidx.datastore.core.DataStore
import androidx.datastore.core.DataStoreFactory
import androidx.datastore.core.Serializer
import androidx.datastore.core.handlers.ReplaceFileCorruptionHandler
import io.github.shiyang1026.tsubasax.model.AppConfig
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.Dispatchers
import kotlinx.coroutines.SupervisorJob
import kotlinx.coroutines.flow.Flow
import kotlinx.coroutines.flow.MutableStateFlow
import kotlinx.coroutines.flow.StateFlow
import kotlinx.coroutines.flow.asStateFlow
import kotlinx.coroutines.flow.first
import kotlinx.coroutines.sync.Mutex
import kotlinx.coroutines.sync.withLock
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import timber.log.Timber
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream
import java.nio.charset.StandardCharsets
import java.security.GeneralSecurityException

enum class ConfigRecoveryReason {
    RESTORED_FROM_LAST_GOOD,
    RESET_TO_DEFAULT,
}

data class ConfigRecoveryEvent(
    val reason: ConfigRecoveryReason,
    val detail: String,
    val timestampMillis: Long,
)

class SecureConfigStore(
    storageDir: File,
    private val cryptoProvider: CryptoStreamProvider,
    filePrefix: String = DEFAULT_FILE_PREFIX,
    scope: CoroutineScope = CoroutineScope(SupervisorJob() + Dispatchers.IO),
    private val clockMillis: () -> Long = System::currentTimeMillis,
) {
    private val associatedData = ASSOCIATED_DATA_TAG.toByteArray(StandardCharsets.UTF_8)
    private val backupMutex = Mutex()
    private val _lastRecoveryEvent = MutableStateFlow<ConfigRecoveryEvent?>(null)

    val primaryFile: File = File(storageDir, "$filePrefix.enc")
    val lastGoodFile: File = File(storageDir, "$filePrefix.lastgood.enc")
    val lastRecoveryEvent: StateFlow<ConfigRecoveryEvent?> = _lastRecoveryEvent.asStateFlow()

    private val serializer = EncryptedAppConfigSerializer(cryptoProvider, associatedData)

    private val dataStore: DataStore<AppConfig> =
        DataStoreFactory.create(
            storage =
                AtomicFileStorage(
                    serializer = serializer,
                    produceFile = {
                        storageDir.mkdirs()
                        primaryFile
                    },
                ),
            corruptionHandler =
                ReplaceFileCorruptionHandler { corruption ->
                    recoverFromCorruption(corruption)
                },
            scope = scope,
        )

    val configFlow: Flow<AppConfig> = dataStore.data

    suspend fun current(): AppConfig = dataStore.data.first()

    suspend fun update(transform: (AppConfig) -> AppConfig): AppConfig =
        backupMutex.withLock {
            val updated = dataStore.updateData(transform)
            persistLastGood(updated)
            updated
        }

    suspend fun replace(config: AppConfig): AppConfig = update { config }

    suspend fun clearAll() {
        backupMutex.withLock {
            dataStore.updateData { AppConfig() }
            if (lastGoodFile.exists()) {
                lastGoodFile.delete()
            }
            _lastRecoveryEvent.value = null
        }
    }

    private fun persistLastGood(config: AppConfig) {
        val encrypted = encryptConfig(config)
        AtomicFileWriter.writeBytes(lastGoodFile, encrypted)
    }

    private fun encryptConfig(config: AppConfig): ByteArray {
        val plain = TsubasaJson.codec.encodeToString(config).toByteArray(StandardCharsets.UTF_8)
        val out = ByteArrayOutputStream(plain.size + 128)
        cryptoProvider.newEncryptingStream(out, associatedData).use { enc ->
            enc.write(plain)
        }
        return out.toByteArray()
    }

    private fun decryptConfig(cipherBytes: ByteArray): AppConfig {
        val plain =
            cryptoProvider.newDecryptingStream(ByteArrayInputStream(cipherBytes), associatedData).use { dec ->
                dec.readBytes()
            }
        return TsubasaJson.codec.decodeFromString<AppConfig>(plain.toString(StandardCharsets.UTF_8))
    }

    private fun recoverFromCorruption(corruption: CorruptionException): AppConfig {
        if (lastGoodFile.isFile && lastGoodFile.length() > 0L) {
            try {
                val restored = decryptConfig(lastGoodFile.readBytes())
                val event =
                    ConfigRecoveryEvent(
                        reason = ConfigRecoveryReason.RESTORED_FROM_LAST_GOOD,
                        detail = corruption.message ?: "primary config corrupted",
                        timestampMillis = clockMillis(),
                    )
                _lastRecoveryEvent.value = event
                Timber.tag(LOG_TAG).w("Primary config corrupted; restored from lastGood backup")
                return restored
            } catch (_: IOException) {
                // Fall through to default config reset when backup cannot be read.
            } catch (_: GeneralSecurityException) {
                // Fall through to default config reset when backup authentication fails.
            } catch (_: SerializationException) {
                // Fall through to default config reset when backup JSON is malformed.
            }
        }

        val event =
            ConfigRecoveryEvent(
                reason = ConfigRecoveryReason.RESET_TO_DEFAULT,
                detail = corruption.message ?: "primary and lastGood configs unreadable",
                timestampMillis = clockMillis(),
            )
        _lastRecoveryEvent.value = event
        Timber.tag(LOG_TAG).w("Primary and lastGood configs corrupted; resetting to defaults")
        return AppConfig()
    }

    private class EncryptedAppConfigSerializer(
        private val cryptoProvider: CryptoStreamProvider,
        private val associatedData: ByteArray,
    ) : Serializer<AppConfig> {
        override val defaultValue: AppConfig = AppConfig()

        override suspend fun readFrom(input: InputStream): AppConfig {
            val cipherBytes = input.readBytes()
            if (cipherBytes.isEmpty()) {
                throw CorruptionException("Encrypted config file is empty")
            }
            return try {
                val plainBytes =
                    cryptoProvider
                        .newDecryptingStream(ByteArrayInputStream(cipherBytes), associatedData)
                        .use { dec -> dec.readBytes() }
                TsubasaJson.codec.decodeFromString<AppConfig>(plainBytes.toString(StandardCharsets.UTF_8))
            } catch (ex: GeneralSecurityException) {
                throw CorruptionException("Failed to authenticate encrypted config", ex)
            } catch (ex: SerializationException) {
                throw CorruptionException("Failed to decode config JSON", ex)
            } catch (ex: IOException) {
                throw CorruptionException("Failed to decrypt config stream", ex)
            }
        }

        override suspend fun writeTo(
            t: AppConfig,
            output: OutputStream,
        ) {
            val plainBytes = TsubasaJson.codec.encodeToString(t).toByteArray(StandardCharsets.UTF_8)
            val encrypted = ByteArrayOutputStream(plainBytes.size + 128)
            cryptoProvider.newEncryptingStream(encrypted, associatedData).use { enc ->
                enc.write(plainBytes)
            }
            output.write(encrypted.toByteArray())
            output.flush()
        }
    }

    companion object {
        private const val DEFAULT_FILE_PREFIX = "tsubasax_app_config"
        private const val ASSOCIATED_DATA_TAG = "tsubasax:android:app-config:v1"
        private const val LOG_TAG = "SecureConfigStore"
    }
}
