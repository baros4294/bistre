package dev.bistre.bistre_app

import android.content.Context
import android.security.keystore.KeyGenParameterSpec
import android.security.keystore.KeyPermanentlyInvalidatedException
import android.security.keystore.KeyProperties
import android.util.AtomicFile
import android.util.Log
import java.io.File
import java.security.KeyStore
import java.security.SecureRandom
import javax.crypto.AEADBadTagException
import javax.crypto.BadPaddingException
import javax.crypto.Cipher
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey
import javax.crypto.spec.GCMParameterSpec

/**
 * Typed Android Keystore error surfacing whether the wrapped vault key suffered a permanent
 * invalidation vs. a transient Keystore HAL/TEE failure.
 *
 * Neither condition silently rotates or destroys an existing wrapped vault key.
 */
class VaultKeyException(
    val code: String,
    val permanent: Boolean,
    message: String,
    cause: Throwable? = null,
) : RuntimeException(message, cause) {
    companion object {
        const val CODE_PERMANENTLY_INVALIDATED = "vault_key_permanently_invalidated"
        const val CODE_TRANSIENT_FAILURE = "vault_key_transient_failure"
    }
}

/**
 * Android half of the secret vault (ADR-0010, `SECURITY.md`).
 *
 * A non-exportable AES-256-GCM key in the Android Keystore (StrongBox when the device has one,
 * otherwise TEE) wraps a random 32-byte vault data key. Only the wrapped form is stored, in
 * `noBackupFilesDir` (never part of Auto Backup). The Rust core receives the unwrapped data key
 * through `init_runtime` and seals every vault entry with it; this class never sees API keys.
 *
 * Safety invariant:
 * - If a wrapped key already exists on disk and unwrapping fails, NEVER silently overwrite or
 *   rotate the wrapped key. Distinguish `KeyPermanentlyInvalidatedException` (and authenticated
 *   GCM tag/format corruption) from transient Keystore HAL/TEE/lockscreen failures and fail
 *   closed with a typed [VaultKeyException] so explicit user recovery is required.
 */
object VaultKeyStore {
    private const val KEYSTORE = "AndroidKeyStore"
    private const val ALIAS = "bistre_vault_kek_v1"
    internal const val WRAPPED_FILE = "bistre_vault.key.wrapped"
    internal const val VAULT_BLOB_FILE = "bistre_vault.local.json"
    private const val WIPE_MARKER = "erase-on-start"
    private const val FORMAT_VERSION: Byte = 1
    private const val IV_LEN = 12
    private const val TAG_BITS = 128
    internal const val DATA_KEY_LEN = 32

    internal interface KeyBackend {
        fun loadOrCreateKek(): SecretKey
        fun deleteKek()
        fun wrap(kek: SecretKey, dataKey: ByteArray): ByteArray
        fun unwrap(kek: SecretKey, stored: ByteArray): ByteArray
    }

    @Volatile
    internal var backendOverride: KeyBackend? = null

    private val defaultBackend = object : KeyBackend {
        override fun loadOrCreateKek(): SecretKey = loadOrCreateAndroidKek()

        override fun deleteKek() {
            val ks = KeyStore.getInstance(KEYSTORE).apply { load(null) }
            if (ks.containsAlias(ALIAS)) ks.deleteEntry(ALIAS)
        }

        override fun wrap(kek: SecretKey, dataKey: ByteArray): ByteArray = wrapAesGcm(kek, dataKey)

        override fun unwrap(kek: SecretKey, stored: ByteArray): ByteArray = unwrapAesGcm(kek, stored)
    }

    private fun activeBackend(): KeyBackend = backendOverride ?: defaultBackend

    /**
     * Returns true when a wrapped vault key, encrypted vault blob, or pending erase marker
     * exists on disk. Used on startup to avoid Android Keystore Binder IPC on clean installs.
     */
    fun hasVaultMaterialOnDisk(context: Context): Boolean {
        val dataDir = File(context.filesDir, "bistre_data")
        return File(context.noBackupFilesDir, WRAPPED_FILE).exists() ||
            File(dataDir, VAULT_BLOB_FILE).exists() ||
            File(dataDir, WIPE_MARKER).exists()
    }

    /**
     * Returns the existing vault data key when vault material already exists on disk, or `null`
     * on a clean install without invoking Android Keystore Binder IPC.
     */
    fun obtainExistingDataKey(context: Context): ByteArray? {
        if (!hasVaultMaterialOnDisk(context)) return null
        return obtainDataKey(context)
    }

    /**
     * Returns the vault data key, creating and wrapping a new one ONLY on first use (when no
     * wrapped key file exists on disk). Existing wrapped keys are never silently rotated on error.
     */
    fun obtainDataKey(context: Context): ByteArray {
        val wipeMarker = File(File(context.filesDir, "bistre_data"), WIPE_MARKER)
        if (wipeMarker.exists()) {
            eraseVaultKeyMaterial(context)
        }
        val backend = activeBackend()
        val file = AtomicFile(File(context.noBackupFilesDir, WRAPPED_FILE))
        val stored = if (file.baseFile.exists()) file.readFully() else null

        val kek = try {
            backend.loadOrCreateKek()
        } catch (err: Exception) {
            throw classifyKeystoreError(err, hadExistingWrappedKey = stored != null)
        }

        if (stored != null) {
            return try {
                backend.unwrap(kek, stored)
            } catch (err: Exception) {
                Log.w("Bistre", "vault key unwrap failed: ${err.javaClass.simpleName}")
                throw classifyKeystoreError(err, hadExistingWrappedKey = true)
            }
        }

        return createAndPersistNewKey(file, backend, kek)
    }

    internal fun classifyKeystoreError(
        err: Throwable,
        hadExistingWrappedKey: Boolean,
    ): VaultKeyException {
        if (err is VaultKeyException) return err
        val isPermanent = err is KeyPermanentlyInvalidatedException ||
            (hadExistingWrappedKey && (
                err is AEADBadTagException ||
                    err is BadPaddingException ||
                    err is IllegalArgumentException
                ))
        return if (isPermanent) {
            VaultKeyException(
                code = VaultKeyException.CODE_PERMANENTLY_INVALIDATED,
                permanent = true,
                message = "Android Keystore vault key was permanently invalidated; explicit user recovery is required.",
                cause = err,
            )
        } else {
            VaultKeyException(
                code = VaultKeyException.CODE_TRANSIENT_FAILURE,
                permanent = false,
                message = "Transient Android Keystore failure (${err.javaClass.simpleName}); existing vault key preserved.",
                cause = err,
            )
        }
    }

    private fun createAndPersistNewKey(
        file: AtomicFile,
        backend: KeyBackend,
        kek: SecretKey,
    ): ByteArray {
        val dataKey = ByteArray(DATA_KEY_LEN).also { SecureRandom().nextBytes(it) }
        val wrapped = backend.wrap(kek, dataKey)
        val out = file.startWrite()
        try {
            out.write(wrapped)
            file.finishWrite(out)
        } catch (err: Exception) {
            file.failWrite(out)
            throw err
        }
        return dataKey
    }

    private fun eraseVaultKeyMaterial(context: Context) {
        val noBackup = context.noBackupFilesDir
        noBackup.listFiles()?.forEach { candidate ->
            if (candidate.name == WRAPPED_FILE || candidate.name.startsWith("$WRAPPED_FILE.")) {
                if (!candidate.delete()) {
                    Log.w("Bistre", "could not delete wrapped vault key file: ${candidate.name}")
                }
            }
        }
        runCatching {
            activeBackend().deleteKek()
        }.onFailure {
            Log.w("Bistre", "could not delete Keystore alias during erase: ${it.javaClass.simpleName}")
        }
        clearCacheDir(context.cacheDir)
        context.externalCacheDir?.let { clearCacheDir(it) }
    }

    private fun clearCacheDir(dir: File) {
        dir.listFiles()?.forEach { child ->
            runCatching { child.deleteRecursively() }
                .onFailure { Log.w("Bistre", "could not delete cache entry during erase: ${child.name}") }
        }
    }

    private fun loadOrCreateAndroidKek(): SecretKey {
        val ks = KeyStore.getInstance(KEYSTORE).apply { load(null) }
        (ks.getKey(ALIAS, null) as? SecretKey)?.let { return it }
        return try {
            generateKek(strongBox = true)
        } catch (err: Exception) {
            Log.i("Bistre", "StrongBox KEK unavailable (${err.javaClass.simpleName}); falling back to TEE")
            generateKek(strongBox = false)
        }
    }

    private fun generateKek(strongBox: Boolean): SecretKey {
        val spec = KeyGenParameterSpec.Builder(
            ALIAS,
            KeyProperties.PURPOSE_ENCRYPT or KeyProperties.PURPOSE_DECRYPT,
        )
            .setBlockModes(KeyProperties.BLOCK_MODE_GCM)
            .setEncryptionPaddings(KeyProperties.ENCRYPTION_PADDING_NONE)
            .setKeySize(256)
            .setIsStrongBoxBacked(strongBox)
            .build()
        return KeyGenerator.getInstance(KeyProperties.KEY_ALGORITHM_AES, KEYSTORE).run {
            init(spec)
            generateKey()
        }
    }

    internal fun wrapAesGcm(kek: SecretKey, dataKey: ByteArray): ByteArray {
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.ENCRYPT_MODE, kek)
        val iv = cipher.iv
        require(iv.size == IV_LEN) { "unexpected GCM IV length" }
        return byteArrayOf(FORMAT_VERSION) + iv + cipher.doFinal(dataKey)
    }

    internal fun unwrapAesGcm(kek: SecretKey, stored: ByteArray): ByteArray {
        require(stored.size > 1 + IV_LEN && stored[0] == FORMAT_VERSION) { "unknown wrapped key format" }
        val iv = stored.copyOfRange(1, 1 + IV_LEN)
        val cipher = Cipher.getInstance("AES/GCM/NoPadding")
        cipher.init(Cipher.DECRYPT_MODE, kek, GCMParameterSpec(TAG_BITS, iv))
        val dataKey = cipher.doFinal(stored, 1 + IV_LEN, stored.size - 1 - IV_LEN)
        require(dataKey.size == DATA_KEY_LEN) { "unexpected data key length" }
        return dataKey
    }
}
