package dev.bistre.bistre_app

import android.app.Application
import android.provider.Settings
import android.security.keystore.KeyPermanentlyInvalidatedException
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import java.io.File
import java.security.ProviderException
import javax.crypto.AEADBadTagException
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SecurityStorageTest {
    private lateinit var app: Application

    @Before
    fun setUp() {
        app = ApplicationProvider.getApplicationContext()
        VaultKeyStore.backendOverride = null
        SafWorkspaceMirror.symlinkDetectorOverride = null
        MainActivity.resetTlsVerifierStateForTest()
        File(app.noBackupFilesDir, VaultKeyStore.WRAPPED_FILE).delete()
    }

    @After
    fun tearDown() {
        VaultKeyStore.backendOverride = null
        SafWorkspaceMirror.symlinkDetectorOverride = null
        MainActivity.resetTlsVerifierStateForTest()
    }

    @Test
    fun viewerFilesConfinesOpenInAppToAttachmentsAndSharedExportsOnly() {
        val attachmentsDir = File(app.filesDir, "bistre_data/attachments").apply { mkdirs() }
        val sharedExportsDir = File(app.cacheDir, SharedFiles.SHARED_EXPORTS_DIR).apply { mkdirs() }
        val safExportsDir = File(app.cacheDir, SharedFiles.SAF_EXPORTS_DIR).apply { mkdirs() }
        val otaStagingDir = File(app.filesDir, "bistre_data/ota_staging").apply { mkdirs() }

        val allowedAttachment = File(attachmentsDir, "doc.pdf").apply { writeText("pdf") }
        val allowedShared = File(sharedExportsDir, "paste.png").apply { writeText("png") }
        val blockedDbBackup = File(safExportsDir, "bistre-backup.sqlite3").apply { writeText("db") }
        val blockedCacheRoot = File(app.cacheDir, "bistre_audio_temp.wav").apply { writeText("wav") }
        val blockedPrivateDb = File(app.filesDir, "bistre_data/bistre.sqlite").apply { writeText("sqlite") }
        val blockedOtaApk = File(otaStagingDir, "bistre.apk").apply { writeText("apk") }

        assertNotNull(ViewerFiles.resolveAllowedViewerFile(app, allowedAttachment.absolutePath))
        assertNotNull(ViewerFiles.resolveAllowedViewerFile(app, allowedShared.absolutePath))

        assertNull(ViewerFiles.resolveAllowedViewerFile(app, blockedDbBackup.absolutePath))
        assertNull(ViewerFiles.resolveAllowedViewerFile(app, blockedCacheRoot.absolutePath))
        assertNull(ViewerFiles.resolveAllowedViewerFile(app, blockedPrivateDb.absolutePath))
        assertNull(ViewerFiles.resolveAllowedViewerFile(app, blockedOtaApk.absolutePath))

        // Path traversal out of shared_exports into saf_exports must fail closed.
        val traversal = File(sharedExportsDir, "../saf_exports/bistre-backup.sqlite3").path
        assertNull(ViewerFiles.resolveAllowedViewerFile(app, traversal))

        // Symlink inside allowed directory must be refused.
        SafWorkspaceMirror.symlinkDetectorOverride = { f -> f.canonicalPath == allowedShared.canonicalPath }
        assertNull(ViewerFiles.resolveAllowedViewerFile(app, allowedShared.absolutePath))
    }

    @Test
    fun viewerFilesInstallUpdatePromptsUnknownSourcesWhenPermissionDenied() {
        val otaDir = File(app.filesDir, "bistre_data/ota_staging").apply { mkdirs() }
        val apk = File(otaDir, "bistre.apk").apply { writeText("fake-apk") }

        Shadows.shadowOf(app.packageManager).setCanRequestPackageInstalls(false)
        assertFalse(ViewerFiles.installUpdate(app, apk.absolutePath))
        val launched = Shadows.shadowOf(app).nextStartedActivity
        assertNotNull(launched)
        assertEquals(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, launched.action)
    }

    @Test
    fun vaultKeyStorePreservesWrappedKeyOnTransientErrorAndDistinguishesPermanentInvalidation() {
        val backend = FakeAesKeyBackend()
        VaultKeyStore.backendOverride = backend

        val originalKey = VaultKeyStore.obtainDataKey(app)
        assertEquals(VaultKeyStore.DATA_KEY_LEN, originalKey.size)
        val wrappedFile = File(app.noBackupFilesDir, VaultKeyStore.WRAPPED_FILE)
        assertTrue(wrappedFile.isFile)
        val wrappedBefore = wrappedFile.readBytes()

        // Transient Keystore HAL failure must NOT rotate or overwrite the wrapped key.
        backend.nextUnwrapError = ProviderException("Keystore HAL temporarily busy")
        try {
            VaultKeyStore.obtainDataKey(app)
            fail("Expected VaultKeyException on transient failure")
        } catch (ex: VaultKeyException) {
            assertEquals(VaultKeyException.CODE_TRANSIENT_FAILURE, ex.code)
            assertFalse(ex.permanent)
        }
        assertArrayEquals(wrappedBefore, wrappedFile.readBytes())

        // Once the transient failure clears, the exact original key unwraps cleanly.
        backend.nextUnwrapError = null
        val recoveredKey = VaultKeyStore.obtainDataKey(app)
        assertArrayEquals(originalKey, recoveredKey)

        // Permanent invalidation throws typed permanent error WITHOUT silently destroying the file.
        val permClassified = VaultKeyStore.classifyKeystoreError(
            KeyPermanentlyInvalidatedException("biometric/lockscreen reset"),
            hadExistingWrappedKey = true,
        )
        assertEquals(VaultKeyException.CODE_PERMANENTLY_INVALIDATED, permClassified.code)
        assertTrue(permClassified.permanent)

        backend.nextUnwrapError = AEADBadTagException("Keystore KEK invalidated")
        try {
            VaultKeyStore.obtainDataKey(app)
            fail("Expected VaultKeyException on permanent invalidation")
        } catch (ex: VaultKeyException) {
            assertEquals(VaultKeyException.CODE_PERMANENTLY_INVALIDATED, ex.code)
            assertTrue(ex.permanent)
        }
        assertArrayEquals(wrappedBefore, wrappedFile.readBytes())
    }

    @Test
    fun vaultKeyStoreSkipsKeystoreIpcOnCleanInstallAndCreatesOnExplicitWrite() {
        var kekCalls = 0
        val delegate = FakeAesKeyBackend()
        VaultKeyStore.backendOverride = object : VaultKeyStore.KeyBackend {
            override fun loadOrCreateKek(): SecretKey {
                kekCalls += 1
                return delegate.loadOrCreateKek()
            }

            override fun deleteKek() = delegate.deleteKek()
            override fun wrap(kek: SecretKey, dataKey: ByteArray): ByteArray = delegate.wrap(kek, dataKey)
            override fun unwrap(kek: SecretKey, stored: ByteArray): ByteArray = delegate.unwrap(kek, stored)
        }

        // Clean install: neither wrapped key nor vault blob exists on disk.
        assertFalse(VaultKeyStore.hasVaultMaterialOnDisk(app))
        assertNull(VaultKeyStore.obtainExistingDataKey(app))
        assertEquals("Clean install startup must not invoke Keystore backend", 0, kekCalls)

        // First secret write explicitly calls obtainDataKey, creating and persisting the wrapped key.
        val createdKey = VaultKeyStore.obtainDataKey(app)
        assertEquals(VaultKeyStore.DATA_KEY_LEN, createdKey.size)
        assertEquals(1, kekCalls)
        assertTrue(VaultKeyStore.hasVaultMaterialOnDisk(app))

        // Subsequent startup unwraps the persisted key normally.
        val unwrappedKey = VaultKeyStore.obtainExistingDataKey(app)
        assertNotNull(unwrappedKey)
        assertArrayEquals(createdKey, unwrappedKey)
        assertEquals(2, kekCalls)
    }

    @Test
    fun tlsVerifierInitFailsClosedOnFalseOrException() {
        assertFalse("TLS verifier must start uninitialized", MainActivity.isTlsVerifierInitializedForTest)
        MainActivity.tlsVerifierInitHook = { false }
        try {
            MainActivity.ensureTlsVerifierInitialized(app)
            fail("Expected TlsVerifierInitException when init returns false")
        } catch (ex: TlsVerifierInitException) {
            assertTrue(ex.message.orEmpty().contains("false"))
        }
        assertFalse("Failed init must leave verifier uninitialized", MainActivity.isTlsVerifierInitializedForTest)

        MainActivity.resetTlsVerifierStateForTest()
        MainActivity.tlsVerifierInitHook = { throw UnsatisfiedLinkError("missing libbistre_ffi.so") }
        try {
            MainActivity.ensureTlsVerifierInitialized(app)
            fail("Expected TlsVerifierInitException when native load throws")
        } catch (ex: TlsVerifierInitException) {
            assertTrue(ex.cause is UnsatisfiedLinkError)
        }
        assertFalse("Throwing init must leave verifier uninitialized", MainActivity.isTlsVerifierInitializedForTest)

        MainActivity.resetTlsVerifierStateForTest()
        var initCalls = 0
        MainActivity.tlsVerifierInitHook = {
            initCalls += 1
            true
        }
        MainActivity.ensureTlsVerifierInitialized(app)
        MainActivity.ensureTlsVerifierInitialized(app)
        assertTrue(MainActivity.isTlsVerifierInitializedForTest)
        assertEquals("Lazy TLS verifier init must run once after succeeding", 1, initCalls)
    }

    @Test
    fun viewerFilesBlocksDangerousExtensionsBeforeFileProviderHandoff() {
        val attachmentsDir = File(app.filesDir, "bistre_data/attachments").apply { mkdirs() }
        for (name in listOf("payload.apk", "script.sh", "page.html", "vector.svg", "macro.xlsm", "trick.EXE")) {
            val file = File(attachmentsDir, name).apply { writeText("test") }
            assertTrue("Expected $name to be blocked", ViewerFiles.isBlockedOpenFile(file))
            assertFalse("ViewerFiles.openInApp must refuse $name", ViewerFiles.openInApp(app, file.absolutePath))
        }
        assertTrue(ViewerFiles.isBlockedOpenFile(File(attachmentsDir, "obfuscated.apk . ")))
        for (safeName in listOf("notes.txt", "diagram.png", "report.pdf", "README")) {
            val safe = File(attachmentsDir, safeName)
            assertFalse("Expected $safeName to remain allowed", ViewerFiles.isBlockedOpenFile(safe))
        }
    }

    private class FakeAesKeyBackend : VaultKeyStore.KeyBackend {
        private var key: SecretKey = generateLocalAesKey()
        var nextUnwrapError: Exception? = null

        override fun loadOrCreateKek(): SecretKey = key

        override fun deleteKek() {
            key = generateLocalAesKey()
        }

        override fun wrap(kek: SecretKey, dataKey: ByteArray): ByteArray =
            VaultKeyStore.wrapAesGcm(kek, dataKey)

        override fun unwrap(kek: SecretKey, stored: ByteArray): ByteArray {
            nextUnwrapError?.let { throw it }
            return VaultKeyStore.unwrapAesGcm(kek, stored)
        }

        private fun generateLocalAesKey(): SecretKey =
            KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    }
}
