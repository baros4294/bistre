package dev.bistre.bistre_app

import android.app.Application
import android.net.Uri
import androidx.test.core.app.ApplicationProvider
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.ByteArrayInputStream
import java.io.ByteArrayOutputStream
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.util.concurrent.atomic.AtomicInteger

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class SafWorkspaceMirrorTest {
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
    fun secretPathParityMatchesCoreSecretPathsRules() {
        val forbidden = listOf(
            ".env",
            ".env.local",
            "nested/.env.production",
            ".envrc",
            ".ssh/id_rsa",
            "keys/id_ed25519",
            "certs/server.pem",
            "release.keystore",
            "dir/app.p12",
            ".git/hooks/pre-commit",
            ".git/config",
            ".git/modules/example/config",
            ".git/modules/example/hooks/post-checkout",
            ".git/config.worktree",
            ".git/worktrees/wt1/config.worktree",
            ".git/worktrees/wt1/hooks/post-checkout",
            "submod/.git",
            ".GIT/HEAD",
            ".git./config.worktree",
            "bistre_vault.key.wrapped",
            "bistre.sqlite-wal",
            "../outside.txt",
            "/etc/passwd",
            "CON.txt",
            "COM1",
            "LPT9.log",
            "SECRET~1.ENV",
            "sub/file:ads",
        )
        for (path in forbidden) {
            assertTrue("Expected forbidden: $path", SafWorkspaceMirror.isForbiddenSecretPath(path))
        }
        val allowed = listOf(
            "src/main.rs",
            "README.md",
            ".gitignore",
            ".gitattributes",
            "docs/env_notes.md",
            "config/settings.toml",
            "app/build.gradle.kts",
        )
        for (path in allowed) {
            assertFalse("Expected allowed: $path", SafWorkspaceMirror.isForbiddenSecretPath(path))
        }
    }

    @Test
    fun importTreeEnforcesBoundsAndSkipsHeavyTreesAndSecrets() {
        val fake = FakeSafTreeAccess()
        fake.putFile("src/main.kt", "fun main() {}".toByteArray())
        fake.putFile("README.md", "hello".toByteArray())
        fake.putFile(".env", "API_KEY=secret".toByteArray())
        fake.putFile(".ssh/id_rsa", "private".toByteArray())
        fake.putFile(".git/hooks/pre-commit", "echo pwn".toByteArray())
        fake.putFile("node_modules/pkg/index.js", "module.exports = {}".toByteArray())
        fake.putFile("target/debug/bin", ByteArray(32))
        fake.putFile("oversized.bin", ByteArray(256))
        fake.putFile("extra_over_cap.txt", "capped".toByteArray())

        val treeUri = Uri.parse("content://com.android.externalstorage.documents/tree/primary%3AProj")
        val report = SafWorkspaceMirror.importTree(
            context = app,
            treeUri = treeUri,
            access = fake,
            maxFiles = 2,
            maxTotalBytes = 128L,
            maxSingleFileBytes = 100L,
        )

        val mirrorRoot = File(report.mirrorPath)
        assertTrue(mirrorRoot.isDirectory)
        assertEquals(2, report.importedFiles)
        assertTrue(report.truncatedByLimits)
        assertTrue(report.skippedSecretFiles >= 2)
        assertTrue(report.skippedTreeEntries >= 2)
        assertFalse(File(mirrorRoot, ".env").exists())
        assertFalse(File(mirrorRoot, ".ssh/id_rsa").exists())
        assertFalse(File(mirrorRoot, "node_modules/pkg/index.js").exists())
        assertFalse(File(mirrorRoot, "target/debug/bin").exists())
        assertFalse(File(mirrorRoot, "oversized.bin").exists())
    }

    @Test
    fun resolveConfinedFileRejectsSymlinksAndEscapes() {
        val root = File(app.filesDir, "confined_test").apply {
            deleteRecursively()
            mkdirs()
        }
        val nestedDir = File(root, "sub").apply { mkdirs() }
        val normalFile = File(nestedDir, "ok.txt").apply { writeText("ok") }
        assertNotNull(SafWorkspaceMirror.resolveConfinedFile(root, "sub/ok.txt"))
        assertNull(SafWorkspaceMirror.resolveConfinedFile(root, "../escape.txt"))
        assertNull(SafWorkspaceMirror.resolveConfinedFile(root, ".git/config"))
        assertNull(SafWorkspaceMirror.resolveConfinedFile(root, "node_modules/a.js"))

        // Reject symlink target and symlink ancestor deterministically.
        SafWorkspaceMirror.symlinkDetectorOverride = { f -> f.canonicalPath == normalFile.canonicalPath }
        assertNull(SafWorkspaceMirror.resolveConfinedFile(root, "sub/ok.txt"))

        SafWorkspaceMirror.symlinkDetectorOverride = { f -> f.canonicalPath == nestedDir.canonicalPath }
        assertNull(SafWorkspaceMirror.resolveConfinedFile(root, "sub/new_child.txt"))
    }

    @Test
    fun syncBackHandlesCreateModifyDeleteWithZeroLastModifiedAndDetectsConflicts() {
        val fake = FakeSafTreeAccess(alwaysZeroLastModified = true)
        fake.putFile("src/app.kt", "v1".toByteArray())
        fake.putFile("obsolete.txt", "drop me".toByteArray())
        fake.putFile("conflict_edit.txt", "base-edit".toByteArray())
        fake.putFile("conflict_delete.txt", "base-del".toByteArray())

        val treeUri = Uri.parse("content://com.android.externalstorage.documents/tree/primary%3ASync")
        val imported = SafWorkspaceMirror.importTree(app, treeUri, access = fake)
        val mirrorRoot = File(imported.mirrorPath)

        // Clean local mutations: update, create in new subdir, delete.
        File(mirrorRoot, "src/app.kt").writeText("v2")
        File(mirrorRoot, "docs/added.md").apply {
            parentFile?.mkdirs()
            writeText("new file")
        }
        assertTrue(File(mirrorRoot, "obsolete.txt").delete())

        // Remote side mutates conflict_edit and conflict_delete while lastModified stays 0.
        fake.putFile("conflict_edit.txt", "remote-v2".toByteArray())
        File(mirrorRoot, "conflict_edit.txt").writeText("local-v2")
        fake.putFile("conflict_delete.txt", "remote-updated".toByteArray())
        assertTrue(File(mirrorRoot, "conflict_delete.txt").delete())

        val sync = SafWorkspaceMirror.syncMirrorToSaf(app, imported.mirrorPath, access = fake)
        assertEquals(1, sync.createdCount)
        assertEquals(1, sync.updatedCount)
        assertEquals(1, sync.deletedCount)
        assertEquals("v2", fake.readText("src/app.kt"))
        assertEquals("new file", fake.readText("docs/added.md"))
        assertNull(fake.readText("obsolete.txt"))

        // Conflicts must be reported and remote bytes must NOT be silently overwritten or deleted.
        assertEquals(2, sync.conflicts.size)
        assertTrue(sync.conflicts.any { it.relPath == "conflict_edit.txt" && it.reason == "modified_both_sides" })
        assertTrue(sync.conflicts.any { it.relPath == "conflict_delete.txt" && it.reason == "deleted_locally_modified_remotely" })
        assertEquals("remote-v2", fake.readText("conflict_edit.txt"))
        assertEquals("remote-updated", fake.readText("conflict_delete.txt"))
    }

    @Test
    fun termuxStagingRoutesPrivateMirrorOutsideFilesDirExcludesSecretsAndSyncsBack() {
        val mirrorDir = File(File(app.filesDir, SafWorkspaceMirror.MIRROR_ROOT_DIR), "ws1").apply {
            mkdirs()
        }
        File(mirrorDir, "hello.txt").writeText("initial")
        File(mirrorDir, "conflict.txt").writeText("base")
        File(mirrorDir, "remove_me.txt").writeText("old")
        File(mirrorDir, ".env").writeText("TOKEN=secret")

        assertTrue(SafWorkspaceMirror.isPrivateAppPath(app, mirrorDir.absolutePath))
        assertTrue(SafWorkspaceMirror.isPrivateAppPath(app, "/data/user/0/${app.packageName}/files/saf_workspaces/ws1"))

        val externalStagingBase = File(app.cacheDir.parentFile, "external_termux_staging_test").apply {
            deleteRecursively()
            mkdirs()
        }
        val (effectiveWorkDir, session, err) = TermuxBridge.prepareWorkDirForTermux(
            context = app,
            rawWorkDir = mirrorDir.absolutePath,
            stagingBaseOverride = externalStagingBase,
        )
        assertNull(err)
        assertNotNull(effectiveWorkDir)
        assertNotNull(session)
        assertFalse(SafWorkspaceMirror.isPrivateAppPath(app, effectiveWorkDir!!))
        assertFalse(File(session!!.stagedDir, ".env").exists())
        assertEquals("initial", File(session.stagedDir, "hello.txt").readText())

        // Simulate Termux shell mutations in stagedDir + concurrent mirror edit on conflict.txt.
        File(session.stagedDir, "hello.txt").writeText("from-termux")
        File(session.stagedDir, "created_by_termux.txt").writeText("created")
        assertTrue(File(session.stagedDir, "remove_me.txt").delete())
        File(session.stagedDir, "conflict.txt").writeText("termux-version")
        File(mirrorDir, "conflict.txt").writeText("mirror-concurrent-version")

        val report = SafWorkspaceMirror.syncBackFromTermux(app, session)
        assertEquals("from-termux", File(mirrorDir, "hello.txt").readText())
        assertEquals("created", File(mirrorDir, "created_by_termux.txt").readText())
        assertFalse(File(mirrorDir, "remove_me.txt").exists())
        assertEquals("mirror-concurrent-version", File(mirrorDir, "conflict.txt").readText())
        assertTrue(report.conflicts.any { it.relPath == "conflict.txt" && it.reason == "modified_in_termux_and_mirror" })
        assertFalse(session.stagedDir.exists())
    }

    /** Deterministic in-memory SAF document tree for unit tests. */
    private class FakeSafTreeAccess(
        private val alwaysZeroLastModified: Boolean = false,
    ) : SafWorkspaceMirror.SafTreeAccess {
        private data class Node(
            val id: String,
            val name: String,
            val isDir: Boolean,
            var bytes: ByteArray = ByteArray(0),
            var lastModifiedMs: Long = 0L,
            val children: MutableMap<String, String> = linkedMapOf(),
        )

        private val nextId = AtomicInteger(1)
        private val rootId = "root"
        private val nodes = linkedMapOf<String, Node>(
            rootId to Node(id = rootId, name = "", isDir = true),
        )
        private val pathToId = linkedMapOf<String, String>("" to rootId)

        fun putFile(relPath: String, content: ByteArray) {
            val parts = relPath.split('/').filter { it.isNotEmpty() }
            var parentPath = ""
            var parentId = rootId
            for (i in 0 until parts.size - 1) {
                val seg = parts[i]
                val nextPath = if (parentPath.isEmpty()) seg else "$parentPath/$seg"
                val existing = pathToId[nextPath]
                parentId = existing ?: createDirectory(Uri.EMPTY, parentId, seg)!!
                pathToId[nextPath] = parentId
                parentPath = nextPath
            }
            val existingFileId = pathToId[relPath]
            val id = existingFileId ?: createFile(Uri.EMPTY, parentId, parts.last(), "text/plain")!!
            val node = nodes[id]!!
            node.bytes = content.copyOf()
            node.lastModifiedMs = if (alwaysZeroLastModified) 0L else System.currentTimeMillis()
            pathToId[relPath] = id
        }

        fun readText(relPath: String): String? {
            val id = pathToId[relPath] ?: return null
            val node = nodes[id] ?: return null
            return node.bytes.toString(Charsets.UTF_8)
        }

        override fun rootDocumentId(treeUri: Uri): String = rootId

        override fun listChildren(
            treeUri: Uri,
            parentDocumentId: String,
        ): List<SafWorkspaceMirror.RemoteDocumentEntry> {
            val parent = nodes[parentDocumentId] ?: return emptyList()
            return parent.children.values.mapNotNull { childId ->
                val n = nodes[childId] ?: return@mapNotNull null
                SafWorkspaceMirror.RemoteDocumentEntry(
                    documentId = n.id,
                    name = n.name,
                    isDirectory = n.isDir,
                    lastModifiedMs = if (alwaysZeroLastModified) 0L else n.lastModifiedMs,
                    sizeBytes = n.bytes.size.toLong(),
                )
            }
        }

        override fun openInput(treeUri: Uri, documentId: String): InputStream? =
            nodes[documentId]?.let { ByteArrayInputStream(it.bytes) }

        override fun openOutputTruncate(treeUri: Uri, documentId: String): OutputStream? {
            val node = nodes[documentId] ?: return null
            return object : ByteArrayOutputStream() {
                override fun close() {
                    super.close()
                    node.bytes = toByteArray()
                    node.lastModifiedMs = if (alwaysZeroLastModified) 0L else System.currentTimeMillis()
                }
            }
        }

        override fun createDirectory(treeUri: Uri, parentDocumentId: String, displayName: String): String? {
            val parent = nodes[parentDocumentId] ?: return null
            val existing = parent.children[displayName]
            if (existing != null) return existing
            val id = "d_${nextId.getAndIncrement()}"
            nodes[id] = Node(id = id, name = displayName, isDir = true)
            parent.children[displayName] = id
            rebuildPaths()
            return id
        }

        override fun createFile(
            treeUri: Uri,
            parentDocumentId: String,
            displayName: String,
            mimeType: String,
        ): String? {
            val parent = nodes[parentDocumentId] ?: return null
            val id = "f_${nextId.getAndIncrement()}"
            nodes[id] = Node(id = id, name = displayName, isDir = false)
            parent.children[displayName] = id
            rebuildPaths()
            return id
        }

        override fun deleteDocument(treeUri: Uri, documentId: String): Boolean {
            if (!nodes.containsKey(documentId)) return false
            nodes.remove(documentId)
            for (n in nodes.values) {
                n.children.entries.removeIf { it.value == documentId }
            }
            rebuildPaths()
            return true
        }

        private fun rebuildPaths() {
            pathToId.clear()
            pathToId[""] = rootId
            fun walk(parentId: String, prefix: String) {
                val p = nodes[parentId] ?: return
                for ((name, cid) in p.children) {
                    val rel = if (prefix.isEmpty()) name else "$prefix/$name"
                    pathToId[rel] = cid
                    if (nodes[cid]?.isDir == true) walk(cid, rel)
                }
            }
            walk(rootId, "")
        }
    }
}
