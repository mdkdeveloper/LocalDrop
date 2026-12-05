package dev.localdrop.localdrop

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyProperties
import android.util.Log
import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * The 32-byte key the node seals the device and group keys with (`*.sealed` files in
 * the state folder, `crates/localdrop-node/src/sealed.rs`).
 *
 * It is kept in `file-key.wrapped`, encrypted with an AES-256-GCM key that never leaves
 * the Android Keystore (hardware-backed where the phone has it). A copy of the app's
 * files alone doesn't open the keys. Not bound to the screen lock: transfers run in the
 * background.
 */
object FileKey {
    private const val ALIAS = "localdrop-file-key"
    private const val FILE = "file-key.wrapped"
    private const val TAG = "LocalDrop"

    fun get(context: Context, home: File): ByteArray {
        val file = File(context.filesDir, FILE)
        val wrapper = wrapper()
        if (file.exists()) {
            try {
                return unwrap(wrapper, file.readBytes())
            } catch (e: Exception) {
                // The Keystore key is gone (e.g. a restore onto another phone). The sealed
                // keys can't be opened any more: drop them, and the app asks to join
                // again with a new device identity.
                Log.w(TAG, "can't unwrap the file key, starting over: $e")
                home.listFiles { f -> f.name.endsWith(".sealed") }?.forEach { it.delete() }
            }
        }
        val key = ByteArray(32).also { SecureRandom().nextBytes(it) }
        val tmp = File(context.filesDir, "$FILE.tmp")
        tmp.writeBytes(wrap(wrapper, key))
        if (!tmp.renameTo(file)) error("can't save $FILE")
        return key
    }

    private fun wrapper(): SecretKey {
        val ks = KeyStore.getInstance("AndroidKeyStore").apply { load(null) }
        (ks.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        val gen = KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, "AndroidKeyStore")
        gen.init(
            KeyGenParameterSpec.Builder(
                ALIAS,
                KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
            )
                .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
                .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
                .setKeySize(256)
                .build(),
        )
        return gen.generateKey()
    }

    /** `iv (12) ‖ ciphertext+tag`. */
    private fun wrap(wrapper: SecretKey, key: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.ENCRYPT_MODE, wrapper)
        return c.iv + c.doFinal(key)
    }

    private fun unwrap(wrapper: SecretKey, bytes: ByteArray): ByteArray {
        val c = Cipher.getInstance("AES/GCM/NoPadding")
        c.init(Cipher.DECRYPT_MODE, wrapper, GCMParameterSpec(128, bytes, 0, 12))
        return c.doFinal(bytes, 12, bytes.size - 12).also { require(it.size == 32) }
    }
}
