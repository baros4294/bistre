package dev.bistre.bistre_app

import android.app.Application
import android.app.Service
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.IOException
import java.io.InputStream
import java.io.OutputStream

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class SafHardeningAndServiceTest {
    private lateinit var app: Application

    @Before
    fun setUp() {
        app = ApplicationProvider.getApplicationContext()
        SafWorkspaceMirror.nativeSecretCheckOverride = null
        SafWorkspaceMirror.symlinkDetectorOverride = null
        File(app.filesDir, SafWorkspaceMirror.MIRROR_ROOT_DIR).deleteRecursively()
        File(app.filesDir, SafWorkspaceMirror.MIRROR_META_DIR).deleteRecursively()
    }

    @After
    fun tearDown() {
        SafWorkspaceMirror.nativeSecretCheckOverride = null
        SafWorkspaceMirror.symlinkDetectorOverride = null
    }

    @Test
    fun revokedUriPermissionFailsClosedWithoutWipingLocalMirror() {
        val treeUri = Uri.parse("content://com.android.externalstorage.documents/tree/primary%3AHardenProj")
        val initialAccess = SimpleFakeSafTree().apply {
            put("README.md", "original readme".toByteArray())
            put("src/app.kt", "fun run() = 1".toByteArray())
        }
        val firstImport = SafWorkspaceMirror.importTree(app, treeUri, initialAccess)
        val mirrorRoot = File(firstImport.mirrorPath)
        assertEquals("original readme", File(mirrorRoot, "README.md").readText())
        assertEquals("fun run() = 1", File(mirrorRoot, "src/app.kt").readText())

        // Revoke permissions and retry importTree: must throw SafPermissionRevokedException
        // while keeping previously mirrored files intact on disk.
        val revokedAccess = object : SafWorkspaceMirror.SafTreeAccess by initialAccess {
            override fun listChildren(
                treeUri: Uri,
                parentDocumentId: String,
            ): List<SafWorkspaceMirror.RemoteDocumentEntry> {
                throw SecurityException("Permission Denial: reading provider requires persisted grant")
            }
        }
        try {
            SafWorkspaceMirror.importTree(app, treeUri, revokedAccess)
            fail("Expected SafPermissionRevokedException when URI permission is revoked")
        } catch (err: SafPermissionRevokedException) {
            assertTrue(err.message.orEmpty().contains("Persisted URI permission was revoked"))
        }
        assertEquals("original readme", File(mirrorRoot, "README.md").readText())
        assertEquals("fun run() = 1", File(mirrorRoot, "src/app.kt").readText())

        // syncMirrorToSaf with revoked permission must return a structured error report.
        val syncReport = SafWorkspaceMirror.syncMirrorToSaf(app, firstImport.mirrorPath, revokedAccess)
        assertFalse(syncReport.ok)
        assertTrue(syncReport.error.orEmpty().contains("Persisted URI permission was revoked"))
        assertEquals("original readme", File(mirrorRoot, "README.md").readText())
    }

    @Test
    fun partialCopyFailureRollsBackLocalTempFileAndRemoteOrphan() {
        val treeUri = Uri.parse("content://com.android.externalstorage.documents/tree/primary%3ARollbackProj")
        val baseAccess = SimpleFakeSafTree().apply {
            put("notes.txt", "good baseline content".toByteArray())
        }
        val imported = SafWorkspaceMirror.importTree(app, treeUri, baseAccess)
        val mirrorRoot = File(imported.mirrorPath)
        val notesFile = File(mirrorRoot, "notes.txt")
        assertEquals("good baseline content", notesFile.readText())

        // Simulate a stream that fails mid-transfer during atomic write: existing file must stay intact
        // and no leftover .tmp files may remain.
        val failingStream = object : InputStream() {
            private var emitted = 0
            override fun read(): Int {
                if (emitted < 5) {
                    emitted++
                    return 'X'.code
                }
                throw IOException("Simulated mid-stream disconnect")
            }
        }
        val writeRes = SafMirrorStore.streamToFileAtomicWithSha256(failingStream, notesFile, 1024L)
        assertTrue(writeRes is SafMirrorStore.StreamWriteResult.Failed)
        assertEquals("good baseline content", notesFile.readText())
        val leftoverTemps = mirrorRoot.listFiles { f -> f.name.endsWith(".tmp") }?.toList().orEmpty()
        assertTrue("No temp files should remain after failed write", leftoverTemps.isEmpty())

        // Now create a new local file and simulate a remote write failure after createFile succeeded:
        // SafMirrorSyncEngine must delete the newly created orphaned remote document.
        File(mirrorRoot, "new_file.txt").writeText("new local payload")
        val deletedDocIds = mutableListOf<String>()
        val failingRemoteWrite = object : SafWorkspaceMirror.SafTreeAccess by baseAccess {
            override fun openOutputTruncate(treeUri: Uri, documentId: String): OutputStream {
                return object : OutputStream() {
                    override fun write(b: Int) {
                        throw IOException("Simulated remote write failure")
                    }
                }
            }

            override fun deleteDocument(treeUri: Uri, documentId: String): Boolean {
                deletedDocIds.add(documentId)
                return baseAccess.deleteDocument(treeUri, documentId)
            }
        }
        val report = SafWorkspaceMirror.syncMirrorToSaf(app, imported.mirrorPath, failingRemoteWrite)
        assertFalse(report.ok)
        assertTrue(report.conflicts.any { it.relPath == "new_file.txt" && it.reason == "remote_create_failed" })
        assertEquals(1, deletedDocIds.size)
        assertFalse(baseAccess.hasFile("new_file.txt"))
    }

    @Test
    fun safPathPolicyRejectsControlCharsTraversalAndSymlinks() {
        assertFalse(SafPathPolicy.isSafeChildName("bad\u0000name.txt"))
        assertFalse(SafPathPolicy.isSafeChildName("line\nbreak.txt"))
        assertFalse(SafPathPolicy.isSafeChildName(".."))
        assertFalse(SafPathPolicy.isSafeChildName("a/b"))
        assertTrue(SafPathPolicy.isSafeChildName("valid_file.kt"))

        val root = File(app.cacheDir, "saf_symlink_test").apply { mkdirs() }
        SafWorkspaceMirror.symlinkDetectorOverride = { file -> file.name == "escape.txt" }
        assertNull(SafWorkspaceMirror.resolveConfinedFile(root, "escape.txt"))
        SafWorkspaceMirror.symlinkDetectorOverride = null
        root.deleteRecursively()
    }

    @Test
    fun agentServiceNullIntentRestartStopsCleanlyWithoutLeakingLocks() {
        val controller = Robolectric.buildService(BistreAgentService::class.java).create()
        val service = controller.get()
        val mode = service.onStartCommand(null, 0, 7)
        assertEquals(Service.START_NOT_STICKY, mode)
        assertFalse(BistreAgentService.isRunning)
        controller.destroy()
        assertFalse(BistreAgentService.isRunning)
    }

    @Test
    fun agentServiceResourcesAcquireAndReleaseLocksIdempotently() {
        val resources = AgentServiceResources(
            context = app,
            mainHandler = android.os.Handler(android.os.Looper.getMainLooper()),
            isServiceRunning = { true },
        )
        resources.acquireLocks()
        assertTrue(resources.hasWakeLockForTest)
        assertTrue(resources.hasWifiLockForTest)
        resources.releaseLocks()
        assertFalse(resources.hasWakeLockForTest)
        assertFalse(resources.hasWifiLockForTest)
        resources.releaseLocks()
    }

    private class SimpleFakeSafTree : SafWorkspaceMirror.SafTreeAccess {
        private val files = linkedMapOf<String, ByteArray>()
        private val dirs = linkedSetOf("")
        private var nextId = 1

        fun put(relPath: String, content: ByteArray) {
            val parts = relPath.split('/')
            var prefix = ""
            for (i in 0 until parts.size - 1) {
                prefix = if (prefix.isEmpty()) parts[i] else "$prefix/${parts[i]}"
                dirs.add(prefix)
            }
            files[relPath] = content
        }

        fun hasFile(relPath: String): Boolean = files.containsKey(relPath)

        override fun rootDocumentId(treeUri: Uri): String = "root"

        override fun listChildren(
            treeUri: Uri,
            parentDocumentId: String,
        ): List<SafWorkspaceMirror.RemoteDocumentEntry> {
            val parentRel = if (parentDocumentId == "root") "" else parentDocumentId.removePrefix("dir:")
            val entries = mutableListOf<SafWorkspaceMirror.RemoteDocumentEntry>()
            for (d in dirs) {
                if (d.isEmpty()) continue
                val dParent = d.substringBeforeLast('/', "")
                if (dParent == parentRel) {
                    entries.add(
                        SafWorkspaceMirror.RemoteDocumentEntry(
                            documentId = "dir:$d",
                            name = d.substringAfterLast('/'),
                            isDirectory = true,
                            lastModifiedMs = 1L,
                            sizeBytes = 0L,
                        ),
                    )
                }
            }
            for ((path, bytes) in files) {
                val fParent = path.substringBeforeLast('/', "")
                if (fParent == parentRel) {
                    entries.add(
                        SafWorkspaceMirror.RemoteDocumentEntry(
                            documentId = "file:$path",
                            name = path.substringAfterLast('/'),
                            isDirectory = false,
                            lastModifiedMs = 1L,
                            sizeBytes = bytes.size.toLong(),
                        ),
                    )
                }
            }
            return entries
        }

        override fun openInput(treeUri: Uri, documentId: String): InputStream? {
            val rel = documentId.removePrefix("file:")
            return files[rel]?.let { ByteArrayInputStream(it) }
        }

        override fun openOutputTruncate(treeUri: Uri, documentId: String): OutputStream {
            val rel = documentId.removePrefix("file:")
            return object : ByteArrayOutputStream() {
                override fun close() {
                    super.close()
                    files[rel] = toByteArray()
                }
            }
        }

        override fun createDirectory(treeUri: Uri, parentDocumentId: String, displayName: String): String {
            val parentRel = if (parentDocumentId == "root") "" else parentDocumentId.removePrefix("dir:")
            val rel = if (parentRel.isEmpty()) displayName else "$parentRel/$displayName"
            dirs.add(rel)
            return "dir:$rel"
        }

        override fun createFile(
            treeUri: Uri,
            parentDocumentId: String,
            displayName: String,
            mimeType: String,
        ): String {
            val parentRel = if (parentDocumentId == "root") "" else parentDocumentId.removePrefix("dir:")
            val rel = if (parentRel.isEmpty()) displayName else "$parentRel/$displayName"
            nextId++
            files[rel] = ByteArray(0)
            return "file:$rel"
        }

        override fun deleteDocument(treeUri: Uri, documentId: String): Boolean {
            val rel = documentId.removePrefix("file:")
            return files.remove(rel) != null
        }
    }
}
