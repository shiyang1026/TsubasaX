package io.github.shiyang1026.tsubasax.vpn

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import io.github.shiyang1026.tsubasax.data.storage.AtomicFileWriter
import io.github.shiyang1026.tsubasax.model.TsubasaConstants
import io.github.shiyang1026.tsubasax.model.TsubasaJson
import kotlinx.serialization.SerialName
import kotlinx.serialization.Serializable
import kotlinx.serialization.SerializationException
import kotlinx.serialization.encodeToString
import java.io.File
import java.io.IOException
import java.nio.charset.StandardCharsets
import java.security.GeneralSecurityException
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

@Serializable
data class RuntimeLaunchConfig(
    @SerialName("config_json")
    val configJson: String,
    @SerialName("active_node_name")
    val activeNodeName: String = "",
    @SerialName("outbound_mode")
    val outboundMode: String = TsubasaConstants.OUTBOUND_MODE_RULE,
    @SerialName("allow_lan")
    val allowLan: Boolean = false,
    @SerialName("saved_at_epoch_ms")
    val savedAtEpochMs: Long = 0L,
)

@Serializable
data class RuntimeStateMarker(
    @SerialName("state_code")
    val stateCode: Int = VpnTunnelState.DISCONNECTED.code,
    @SerialName("active_node_name")
    val activeNodeName: String = "",
    @SerialName("outbound_mode")
    val outboundMode: String = TsubasaConstants.OUTBOUND_MODE_RULE,
    @SerialName("connected_since_epoch_ms")
    val connectedSinceEpochMs: Long = 0L,
    @SerialName("last_error")
    val lastError: String? = null,
    @SerialName("process_id")
    val processId: Int = 0,
    @SerialName("updated_at_epoch_ms")
    val updatedAtEpochMs: Long = 0L,
)

interface RuntimePayloadCipher {
    @Throws(GeneralSecurityException::class)
    fun encrypt(
        plaintext: ByteArray,
        associatedData: ByteArray,
    ): ByteArray

    @Throws(GeneralSecurityException::class)
    fun decrypt(
        ciphertext: ByteArray,
        associatedData: ByteArray,
    ): ByteArray
}

class AesGcmRuntimeCipher(
    private val keyProvider: () -> SecretKey,
    private val callerProvidesIv: Boolean = true,
    private val secureRandom: SecureRandom = SecureRandom(),
) : RuntimePayloadCipher {
    override fun encrypt(
        plaintext: ByteArray,
        associatedData: ByteArray,
    ): ByteArray {
        val cipher = Cipher.getInstance(TRANSFORMATION)
        val key = keyProvider()
        if (callerProvidesIv) {
            val iv = ByteArray(GCM_IV_BYTES)
            secureRandom.nextBytes(iv)
            cipher.init(Cipher.ENCRYPT_MODE, key, GCMParameterSpec(GCM_TAG_BITS, iv))
        } else {
            // AndroidKeyStore with randomizedEncryptionRequired=true generates the 12-byte GCM IV internally.
            cipher.init(Cipher.ENCRYPT_MODE, key)
        }
        cipher.updateAAD(associatedData)
        val encrypted = cipher.doFinal(plaintext)
        val iv = cipher.iv
        require(iv != null && iv.size == GCM_IV_BYTES) { "Invalid GCM IV length" }

        val out = ByteArray(HEADER_BYTES + iv.size + encrypted.size)
        out[0] = FORMAT_VERSION
        out[1] = iv.size.toByte()
        System.arraycopy(iv, 0, out, HEADER_BYTES, iv.size)
        System.arraycopy(encrypted, 0, out, HEADER_BYTES + iv.size, encrypted.size)
        return out
    }

    override fun decrypt(
        ciphertext: ByteArray,
        associatedData: ByteArray,
    ): ByteArray {
        if (ciphertext.size <= HEADER_BYTES + GCM_IV_BYTES) {
            throw GeneralSecurityException("Encrypted runtime config payload is truncated")
        }
        val version = ciphertext[0]
        if (version != FORMAT_VERSION) {
            throw GeneralSecurityException("Unsupported runtime config cipher version: $version")
        }
        val ivLen = ciphertext[1].toInt() and 0xFF
        if (ivLen != GCM_IV_BYTES || ciphertext.size <= HEADER_BYTES + ivLen) {
            throw GeneralSecurityException("Invalid runtime config IV length: $ivLen")
        }
        val iv = ciphertext.copyOfRange(HEADER_BYTES, HEADER_BYTES + ivLen)
        val cipher = Cipher.getInstance(TRANSFORMATION)
        cipher.init(Cipher.DECRYPT_MODE, keyProvider(), GCMParameterSpec(GCM_TAG_BITS, iv))
        cipher.updateAAD(associatedData)
        return cipher.doFinal(ciphertext, HEADER_BYTES + ivLen, ciphertext.size - HEADER_BYTES - ivLen)
    }

    companion object {
        private const val TRANSFORMATION = "AES/GCM/NoPadding"
        private const val FORMAT_VERSION: Byte = 0x01
        private const val HEADER_BYTES = 2
        private const val GCM_IV_BYTES = 12
        private const val GCM_TAG_BITS = 128
        private const val AES_KEY_BITS = 256
        private const val ANDROID_KEYSTORE_PROVIDER = "AndroidKeyStore"
        private const val ANDROID_KEY_ALIAS = "tsubasax_runtime_launch_aes_gcm_v1"

        private val keystoreLock = Any()

        fun androidKeyStore(): AesGcmRuntimeCipher =
            AesGcmRuntimeCipher(
                keyProvider = ::getOrCreateAndroidKeyStoreKey,
                callerProvidesIv = false,
            )

        fun inMemoryForTesting(): AesGcmRuntimeCipher {
            val generator = KeyGenerator.getInstance("AES")
            generator.init(AES_KEY_BITS)
            val key = generator.generateKey()
            return AesGcmRuntimeCipher(keyProvider = { key }, callerProvidesIv = true)
        }

        private fun getOrCreateAndroidKeyStoreKey(): SecretKey =
            synchronized(keystoreLock) {
                val keyStore = KeyStore.getInstance(ANDROID_KEYSTORE_PROVIDER).apply { load(null) }
                val existing = keyStore.getKey(ANDROID_KEY_ALIAS, null) as? SecretKey
                if (existing != null) {
                    return existing
                }
                val generator = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, ANDROID_KEYSTORE_PROVIDER)
                val spec =
                    KeyGenParameterSpec
                        .Builder(
                            ANDROID_KEY_ALIAS,
                            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
                        ).setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                        .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                        .setKeySize(AES_KEY_BITS)
                        .setRandomizedEncryptionRequired(true)
                        .build()
                generator.init(spec)
                generator.generateKey()
            }
    }
}

class RuntimeConfigStore(
    private val runtimeDir: File,
    private val cipher: RuntimePayloadCipher = AesGcmRuntimeCipher.androidKeyStore(),
) {
    private val activeProfileFile: File
        get() = File(runtimeDir, ACTIVE_PROFILE_FILE_NAME)

    private val legacyPlaintextFile: File
        get() = File(runtimeDir, LEGACY_PLAINTEXT_FILE_NAME)

    private val stateMarkerFile: File
        get() = File(runtimeDir, STATE_MARKER_FILE_NAME)

    @Throws(IOException::class)
    fun writeLaunchConfig(config: RuntimeLaunchConfig): File {
        val plaintext = TsubasaJson.codec.encodeToString(config).toByteArray(StandardCharsets.UTF_8)
        val encrypted =
            try {
                cipher.encrypt(plaintext, LAUNCH_CONFIG_AAD)
            } catch (ex: GeneralSecurityException) {
                throw IOException("Failed to encrypt runtime launch config: ${ex.message}", ex)
            }
        AtomicFileWriter.writeBytes(activeProfileFile, encrypted)
        if (legacyPlaintextFile.isFile) {
            legacyPlaintextFile.delete()
        }
        return activeProfileFile
    }

    fun readLaunchConfig(filePath: String? = null): RuntimeLaunchConfig? {
        val target = resolveSafeFile(filePath) ?: activeProfileFile
        if (!target.isFile) return null
        return try {
            val encrypted = target.readBytes()
            val plaintext = cipher.decrypt(encrypted, LAUNCH_CONFIG_AAD)
            val raw = String(plaintext, StandardCharsets.UTF_8)
            TsubasaJson.codec.decodeFromString<RuntimeLaunchConfig>(raw)
        } catch (_: IOException) {
            null
        } catch (_: GeneralSecurityException) {
            null
        } catch (_: SerializationException) {
            null
        }
    }

    fun hasLaunchConfig(): Boolean = activeProfileFile.isFile && activeProfileFile.length() > 0L

    fun writeStateMarker(marker: RuntimeStateMarker) {
        try {
            val encoded = TsubasaJson.codec.encodeToString(marker)
            AtomicFileWriter.writeBytes(stateMarkerFile, encoded.toByteArray(StandardCharsets.UTF_8))
        } catch (_: IOException) {
            // Marker persistence is best-effort for Quick Settings tile synchronization.
        }
    }

    fun readStateMarker(): RuntimeStateMarker {
        if (!stateMarkerFile.isFile) {
            return RuntimeStateMarker()
        }
        return try {
            val raw = stateMarkerFile.readText(StandardCharsets.UTF_8)
            TsubasaJson.codec.decodeFromString<RuntimeStateMarker>(raw)
        } catch (_: IOException) {
            RuntimeStateMarker()
        } catch (_: SerializationException) {
            RuntimeStateMarker()
        }
    }

    private fun resolveSafeFile(rawPath: String?): File? {
        val trimmed = rawPath?.trim().orEmpty()
        if (trimmed.isEmpty()) return null
        return try {
            val rootCanonical = runtimeDir.canonicalPath
            val candidate = File(trimmed).canonicalFile
            val isContained =
                candidate.path == rootCanonical ||
                    candidate.path.startsWith(rootCanonical + File.separator)
            if (isContained) candidate else null
        } catch (_: IOException) {
            null
        }
    }

    companion object {
        private const val RUNTIME_DIR_NAME = "tsubasax-runtime"
        private const val ACTIVE_PROFILE_FILE_NAME = "active-profile.enc"
        private const val LEGACY_PLAINTEXT_FILE_NAME = "active-profile.json"
        private const val STATE_MARKER_FILE_NAME = "vpn-state.json"
        private val LAUNCH_CONFIG_AAD =
            "tsubasax:android:runtime-launch:v1".toByteArray(StandardCharsets.UTF_8)

        fun forContext(context: Context): RuntimeConfigStore =
            RuntimeConfigStore(File(context.noBackupFilesDir, RUNTIME_DIR_NAME))
    }
}
