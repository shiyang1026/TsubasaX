package io.github.shiyang1026.tsubasax.data.storage

import android.content.Context
import com.google.crypto.tink.KeyTemplates
import com.google.crypto.tink.KeysetHandle
import com.google.crypto.tink.RegistryConfiguration
import com.google.crypto.tink.StreamingAead
import com.google.crypto.tink.integration.android.AndroidKeysetManager
import com.google.crypto.tink.streamingaead.StreamingAeadConfig
import java.io.InputStream
import java.io.OutputStream

interface CryptoStreamProvider {
    fun newEncryptingStream(
        output: OutputStream,
        associatedData: ByteArray,
    ): OutputStream

    fun newDecryptingStream(
        input: InputStream,
        associatedData: ByteArray,
    ): InputStream
}

class TinkAndroidCryptoStreamProvider(
    context: Context,
    private val keysetName: String = DEFAULT_KEYSET_NAME,
    private val prefFileName: String = DEFAULT_PREF_FILE_NAME,
    private val masterKeyUri: String = DEFAULT_MASTER_KEY_URI,
) : CryptoStreamProvider {
    private val appContext = context.applicationContext

    private val streamingAead: StreamingAead by lazy {
        TinkInitializer.ensureRegistered()
        val handle =
            AndroidKeysetManager
                .Builder()
                .withSharedPref(appContext, keysetName, prefFileName)
                .withKeyTemplate(KeyTemplates.get(KEY_TEMPLATE_NAME))
                .withMasterKeyUri(masterKeyUri)
                .build()
                .keysetHandle
        handle.getPrimitive(RegistryConfiguration.get(), StreamingAead::class.java)
    }

    override fun newEncryptingStream(
        output: OutputStream,
        associatedData: ByteArray,
    ): OutputStream = streamingAead.newEncryptingStream(output, associatedData)

    override fun newDecryptingStream(
        input: InputStream,
        associatedData: ByteArray,
    ): InputStream = streamingAead.newDecryptingStream(input, associatedData)

    companion object {
        const val DEFAULT_KEYSET_NAME = "tsubasax_config_streaming_keyset"
        const val DEFAULT_PREF_FILE_NAME = "tsubasax_tink_keyset_prefs"
        const val DEFAULT_MASTER_KEY_URI = "android-keystore://tsubasax_config_master_key"
        internal const val KEY_TEMPLATE_NAME = "AES256_GCM_HKDF_4KB"
    }
}

class TinkInMemoryCryptoStreamProvider(
    keysetHandle: KeysetHandle? = null,
) : CryptoStreamProvider {
    private val streamingAead: StreamingAead

    init {
        TinkInitializer.ensureRegistered()
        val handle = keysetHandle ?: KeysetHandle.generateNew(KeyTemplates.get(KEY_TEMPLATE_NAME))
        streamingAead = handle.getPrimitive(RegistryConfiguration.get(), StreamingAead::class.java)
    }

    override fun newEncryptingStream(
        output: OutputStream,
        associatedData: ByteArray,
    ): OutputStream = streamingAead.newEncryptingStream(output, associatedData)

    override fun newDecryptingStream(
        input: InputStream,
        associatedData: ByteArray,
    ): InputStream = streamingAead.newDecryptingStream(input, associatedData)

    companion object {
        private const val KEY_TEMPLATE_NAME = TinkAndroidCryptoStreamProvider.KEY_TEMPLATE_NAME
    }
}

private object TinkInitializer {
    @Volatile
    private var registered = false

    fun ensureRegistered() {
        if (registered) return
        synchronized(this) {
            if (!registered) {
                StreamingAeadConfig.register()
                registered = true
            }
        }
    }
}
