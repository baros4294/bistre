package dev.bistre.bistre_app

import android.content.Context
import android.net.Uri
import android.util.Log
import android.webkit.MimeTypeMap
import java.io.File
import java.security.MessageDigest
import java.util.Locale

/**
 * Conflict-checked SHA-256 sync-back engine for SAF workspace mirrors.
 * Verifies remote baselines before overwriting or deleting, rolls back partial remote file
 * creations on write failures, and fails closed with structured errors on revoked permissions.
 */
internal object SafMirrorSyncEngine {
    private data class RemoteTreeIndex(
        val rootDocId: String,
        val dirs: MutableMap<String, String>,
        val files: MutableMap<String, SafWorkspaceMirror.RemoteDocumentEntry>,
    )

    private class SyncCounters {
        val conflicts = mutableListOf<SafWorkspaceMirror.SyncConflict>()
        var created = 0
        var updated = 0
        var deleted = 0
        var skipped = 0
    }

    fun syncMirrorToSafLocked(
        context: Context,
        mirrorPath: String,
        access: SafWorkspaceMirror.SafTreeAccess,
        isForbiddenSecret: (String) -> Boolean,
    ): SafWorkspaceMirror.SyncReport {
        val state = SafMirrorStore.findMirrorStateByPath(context, mirrorPath)
            ?: return SafWorkspaceMirror.SyncReport(
                mirrorPath = mirrorPath,
                error = "SAF workspace sync failed: Mirror metadata was not found for $mirrorPath. " +
                    "Re-select the workspace folder to re-import it.",
            )
        val mirrorRoot = File(state.mirrorPath)
        if (!mirrorRoot.isDirectory || SafPathPolicy.isSymlink(mirrorRoot)) {
            return SafWorkspaceMirror.SyncReport(
                mirrorPath = mirrorPath,
                error = "SAF workspace sync failed: Local mirror root is unavailable or is a symlink. " +
                    "Re-select the workspace folder to rebuild the mirror.",
            )
        }
        val treeUri = Uri.parse(state.treeUri)
        val localFiles = SafMirrorStore.scanLocalFiles(mirrorRoot, isForbiddenSecret)
        val remoteIndex = try {
            indexRemoteTree(treeUri, access)
        } catch (_: SecurityException) {
            return SafWorkspaceMirror.SyncReport(
                mirrorPath = state.mirrorPath,
                error = "SAF workspace sync failed: Persisted URI permission was revoked for ${state.treeUri}. " +
                    "Re-select the workspace folder to restore access.",
            )
        } catch (err: SafTransferException) {
            return SafWorkspaceMirror.SyncReport(mirrorPath = state.mirrorPath, error = err.message)
        }

        val counters = SyncCounters()
        try {
            val allPaths = (localFiles.keys + state.files.keys).sorted()
            for (relPath in allPaths) {
                if (isForbiddenSecret(relPath)) {
                    counters.skipped++
                    continue
                }
                val localFile = localFiles[relPath]
                val baseline = state.files[relPath]
                val remoteEntry = remoteIndex.files[relPath]
                when {
                    localFile != null && baseline == null ->
                        syncNewLocalFile(treeUri, relPath, localFile, remoteEntry, remoteIndex, state, access, counters)
                    localFile != null && baseline != null ->
                        syncModifiedLocalFile(treeUri, relPath, localFile, baseline, remoteEntry, state, access, counters)
                    localFile == null && baseline != null ->
                        syncDeletedLocalFile(treeUri, relPath, baseline, remoteEntry, state, access, counters)
                }
            }
        } catch (_: SecurityException) {
            return SafWorkspaceMirror.SyncReport(
                mirrorPath = state.mirrorPath,
                createdCount = counters.created,
                updatedCount = counters.updated,
                deletedCount = counters.deleted,
                skippedCount = counters.skipped,
                conflicts = counters.conflicts,
                error = "SAF workspace sync failed: Persisted URI permission was revoked for ${state.treeUri}. " +
                    "Re-select the workspace folder to restore access.",
            )
        }

        SafMirrorStore.saveMirrorState(context, state)
        return SafWorkspaceMirror.SyncReport(
            mirrorPath = state.mirrorPath,
            createdCount = counters.created,
            updatedCount = counters.updated,
            deletedCount = counters.deleted,
            skippedCount = counters.skipped,
            conflicts = counters.conflicts,
        )
    }

    private fun syncNewLocalFile(
        treeUri: Uri,
        relPath: String,
        localFile: File,
        remoteEntry: SafWorkspaceMirror.RemoteDocumentEntry?,
        remoteIndex: RemoteTreeIndex,
        state: SafWorkspaceMirror.MirrorState,
        access: SafWorkspaceMirror.SafTreeAccess,
        counters: SyncCounters,
    ) {
        val localHash = SafMirrorStore.sha256File(localFile) ?: return
        if (remoteEntry != null) {
            val remoteHash = hashRemoteDocument(treeUri, remoteEntry.documentId, access)
            if (remoteHash == localHash) {
                state.files[relPath] = SafWorkspaceMirror.MirrorFileBaseline(
                    sha256 = localHash,
                    lastModifiedMs = remoteEntry.lastModifiedMs,
                    sizeBytes = localFile.length(),
                    documentId = remoteEntry.documentId,
                )
                counters.skipped++
            } else {
                counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "created_locally_and_remotely"))
            }
            return
        }
        val docId = createRemoteFileWithParents(treeUri, relPath, remoteIndex, access)
        if (docId == null) {
            counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "remote_create_failed"))
            return
        }
        if (!writeFileToRemote(treeUri, docId, localFile, access)) {
            runCatching { access.deleteDocument(treeUri, docId) }
            counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "remote_create_failed"))
            return
        }
        counters.created++
        state.files[relPath] = SafWorkspaceMirror.MirrorFileBaseline(
            sha256 = localHash,
            lastModifiedMs = 0L,
            sizeBytes = localFile.length(),
            documentId = docId,
        )
    }

    private fun syncModifiedLocalFile(
        treeUri: Uri,
        relPath: String,
        localFile: File,
        baseline: SafWorkspaceMirror.MirrorFileBaseline,
        remoteEntry: SafWorkspaceMirror.RemoteDocumentEntry?,
        state: SafWorkspaceMirror.MirrorState,
        access: SafWorkspaceMirror.SafTreeAccess,
        counters: SyncCounters,
    ) {
        val localHash = SafMirrorStore.sha256File(localFile) ?: return
        if (localHash == baseline.sha256) {
            counters.skipped++
            return
        }
        if (remoteEntry == null) {
            counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "modified_locally_deleted_remotely"))
            return
        }
        val remoteHash = hashRemoteDocument(treeUri, remoteEntry.documentId, access)
        if (remoteHash == null) {
            counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "remote_unreadable"))
            return
        }
        if (remoteHash != baseline.sha256 && remoteHash != localHash) {
            counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "modified_both_sides"))
            return
        }
        if (remoteHash != localHash && !writeFileToRemote(treeUri, remoteEntry.documentId, localFile, access)) {
            counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "remote_write_failed"))
            return
        }
        counters.updated++
        state.files[relPath] = SafWorkspaceMirror.MirrorFileBaseline(
            sha256 = localHash,
            lastModifiedMs = remoteEntry.lastModifiedMs,
            sizeBytes = localFile.length(),
            documentId = remoteEntry.documentId,
        )
    }

    private fun syncDeletedLocalFile(
        treeUri: Uri,
        relPath: String,
        baseline: SafWorkspaceMirror.MirrorFileBaseline,
        remoteEntry: SafWorkspaceMirror.RemoteDocumentEntry?,
        state: SafWorkspaceMirror.MirrorState,
        access: SafWorkspaceMirror.SafTreeAccess,
        counters: SyncCounters,
    ) {
        if (remoteEntry == null) {
            state.files.remove(relPath)
            return
        }
        val remoteHash = hashRemoteDocument(treeUri, remoteEntry.documentId, access)
        if (remoteHash == null || remoteHash != baseline.sha256) {
            counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "deleted_locally_modified_remotely"))
            return
        }
        if (access.deleteDocument(treeUri, remoteEntry.documentId)) {
            state.files.remove(relPath)
            counters.deleted++
        } else {
            counters.conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "remote_delete_failed"))
        }
    }

    private fun indexRemoteTree(
        treeUri: Uri,
        access: SafWorkspaceMirror.SafTreeAccess,
    ): RemoteTreeIndex {
        val rootDocId = access.rootDocumentId(treeUri)
        val dirs = mutableMapOf("" to rootDocId)
        val files = mutableMapOf<String, SafWorkspaceMirror.RemoteDocumentEntry>()
        fun walk(parentId: String, prefix: String, depth: Int) {
            if (depth > SafWorkspaceMirror.MAX_MIRROR_DEPTH) return
            for (child in access.listChildren(treeUri, parentId)) {
                val name = child.name.trim()
                if (!SafPathPolicy.isSafeChildName(name)) continue
                val rel = if (prefix.isEmpty()) name else "$prefix/$name"
                if (child.isDirectory) {
                    if (name.lowercase(Locale.ROOT) in SafPathPolicy.SKIPPED_TREE_DIRS) continue
                    dirs[rel] = child.documentId
                    walk(child.documentId, rel, depth + 1)
                } else {
                    files[rel] = child
                }
            }
        }
        walk(rootDocId, "", 0)
        return RemoteTreeIndex(rootDocId, dirs, files)
    }

    private fun createRemoteFileWithParents(
        treeUri: Uri,
        relPath: String,
        index: RemoteTreeIndex,
        access: SafWorkspaceMirror.SafTreeAccess,
    ): String? {
        val segments = relPath.split('/')
        var parentRel = ""
        var parentId = index.rootDocId
        for (i in 0 until segments.size - 1) {
            val seg = segments[i]
            val nextRel = if (parentRel.isEmpty()) seg else "$parentRel/$seg"
            val existing = index.dirs[nextRel]
            parentId = existing ?: (access.createDirectory(treeUri, parentId, seg) ?: return null)
            index.dirs[nextRel] = parentId
            parentRel = nextRel
        }
        val fileName = segments.last()
        val ext = fileName.substringAfterLast('.', "").lowercase(Locale.ROOT)
        val mime = MimeTypeMap.getSingleton().getMimeTypeFromExtension(ext) ?: "application/octet-stream"
        return access.createFile(treeUri, parentId, fileName, mime)
    }

    private fun writeFileToRemote(
        treeUri: Uri,
        documentId: String,
        localFile: File,
        access: SafWorkspaceMirror.SafTreeAccess,
    ): Boolean {
        val out = access.openOutputTruncate(treeUri, documentId) ?: return false
        return try {
            out.use { output ->
                localFile.inputStream().use { input ->
                    val buf = ByteArray(32 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        output.write(buf, 0, n)
                    }
                }
                output.flush()
            }
            true
        } catch (err: SecurityException) {
            throw err
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF remote write failed for $documentId: ${err.message}")
            false
        }
    }

    private fun hashRemoteDocument(
        treeUri: Uri,
        documentId: String,
        access: SafWorkspaceMirror.SafTreeAccess,
    ): String? {
        val input = access.openInput(treeUri, documentId) ?: return null
        return try {
            val digest = MessageDigest.getInstance("SHA-256")
            val buf = ByteArray(32 * 1024)
            var total = 0L
            input.use { src ->
                while (true) {
                    val n = src.read(buf)
                    if (n < 0) break
                    total += n
                    if (total > SafWorkspaceMirror.MAX_MIRROR_SINGLE_FILE_BYTES) return null
                    digest.update(buf, 0, n)
                }
            }
            SafMirrorStore.bytesToHex(digest.digest())
        } catch (err: SecurityException) {
            throw err
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF remote hash failed for $documentId: ${err.message}")
            null
        }
    }
}
