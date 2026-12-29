package dev.bistre.bistre_app

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.util.Locale

/**
 * Bounded Storage Access Framework (SAF) workspace mirror with explicit SHA-256 baseline
 * conflict-checked sync-back, shared Rust secret-path filtering, symlink rejection, atomic
 * rollback on partial transfer failures, and Termux-accessible external staging (`3C-P0-1`).
 */
object SafWorkspaceMirror {
    private val mirrorWriteLock = Any()

    const val MIRROR_ROOT_DIR = "saf_workspaces"
    const val MIRROR_META_DIR = "saf_workspace_meta"
    const val TERMUX_STAGING_DIR = "termux_staging"

    /** Hard cap on mirrored workspace file count. */
    const val MAX_MIRROR_FILES = 2_000

    /** Hard cap on mirrored workspace aggregate size (`128 MiB`). */
    const val MAX_MIRROR_TOTAL_BYTES = 128L * 1024L * 1024L

    /** Hard cap on any single mirrored file (`16 MiB`). */
    const val MAX_MIRROR_SINGLE_FILE_BYTES = 16L * 1024L * 1024L

    /** Maximum directory nesting depth traversed during import or sync. */
    const val MAX_MIRROR_DEPTH = 24

    /** Heavy VCS/dependency/build trees excluded from SAF mirrors and Termux staging. */
    val SKIPPED_TREE_DIRS: Set<String> = SafPathPolicy.SKIPPED_TREE_DIRS

    data class MirrorFileBaseline(
        val sha256: String,
        val lastModifiedMs: Long,
        val sizeBytes: Long,
        val documentId: String? = null,
    )

    data class MirrorState(
        val mirrorId: String,
        val treeUri: String,
        val mirrorPath: String,
        val files: MutableMap<String, MirrorFileBaseline>,
    )

    data class RemoteDocumentEntry(
        val documentId: String,
        val name: String,
        val isDirectory: Boolean,
        val lastModifiedMs: Long,
        val sizeBytes: Long,
    )

    data class ImportReport(
        val mirrorPath: String,
        val treeUri: String,
        val importedFiles: Int,
        val totalBytes: Long,
        val skippedSecretFiles: Int,
        val skippedTreeEntries: Int,
        val truncatedByLimits: Boolean,
    )

    data class SyncConflict(
        val relPath: String,
        val reason: String,
    ) {
        fun toMap(): Map<String, Any> = mapOf("path" to relPath, "reason" to reason)
    }

    data class SyncReport(
        val mirrorPath: String,
        val createdCount: Int = 0,
        val updatedCount: Int = 0,
        val deletedCount: Int = 0,
        val skippedCount: Int = 0,
        val conflicts: List<SyncConflict> = emptyList(),
        val error: String? = null,
    ) {
        val ok: Boolean get() = error == null && conflicts.isEmpty()

        fun toMap(): Map<String, Any?> = mapOf(
            "ok" to ok,
            "mirrorPath" to mirrorPath,
            "created" to createdCount,
            "updated" to updatedCount,
            "deleted" to deletedCount,
            "skipped" to skippedCount,
            "conflicts" to conflicts.map { it.toMap() },
            "error" to error,
        )
    }

    data class TermuxStageSession(
        val sourceDir: File,
        val stagedDir: File,
        val baselineHashes: Map<String, String>,
    )

    interface SafTreeAccess {
        fun rootDocumentId(treeUri: Uri): String
        fun listChildren(treeUri: Uri, parentDocumentId: String): List<RemoteDocumentEntry>
        fun openInput(treeUri: Uri, documentId: String): InputStream?
        fun openOutputTruncate(treeUri: Uri, documentId: String): OutputStream?
        fun createDirectory(treeUri: Uri, parentDocumentId: String, displayName: String): String?
        fun createFile(treeUri: Uri, parentDocumentId: String, displayName: String, mimeType: String): String?
        fun deleteDocument(treeUri: Uri, documentId: String): Boolean
    }

    /** Real Android `DocumentsContract` implementation of [SafTreeAccess]. */
    class AndroidSafTreeAccess(resolver: ContentResolver) :
        SafTreeAccess by DocumentsContractTreeAccess(resolver)

    @Volatile
    internal var nativeSecretCheckOverride: ((String) -> Boolean)? = null

    @Volatile
    private var nativeLibAvailable: Boolean = false

    internal var symlinkDetectorOverride: ((File) -> Boolean)?
        get() = SafPathPolicy.symlinkDetectorOverride
        set(value) {
            SafPathPolicy.symlinkDetectorOverride = value
        }

    @JvmStatic
    private external fun nativeIsForbiddenSecretPath(path: String): Boolean

    internal fun markNativeLibraryLoaded() {
        nativeLibAvailable = true
    }

    /**
     * Checks `bistre-core`'s canonical secret-path and traversal policy over JNI when loaded,
     * falling back to an exact Kotlin parity implementation in JVM tests without native `.so`.
     */
    fun isForbiddenSecretPath(rawPath: String): Boolean {
        nativeSecretCheckOverride?.let { return it(rawPath) }
        if (nativeLibAvailable) {
            try {
                return nativeIsForbiddenSecretPath(rawPath)
            } catch (_: UnsatisfiedLinkError) {
                nativeLibAvailable = false
            }
        }
        return SafPathPolicy.isForbiddenSecretPathKotlinParity(rawPath)
    }

    internal fun isForbiddenSecretPathKotlinParity(raw: String): Boolean =
        SafPathPolicy.isForbiddenSecretPathKotlinParity(raw)

    fun isSymlink(file: File): Boolean = SafPathPolicy.isSymlink(file)

    fun resolveConfinedFile(root: File, relPath: String): File? =
        SafPathPolicy.resolveConfinedFile(root, relPath, ::isForbiddenSecretPath)

    fun normalizeRelPath(raw: String): String? = SafPathPolicy.normalizeRelPath(raw)

    fun isPrivateAppPath(context: Context, path: String): Boolean =
        SafPathPolicy.isPrivateAppPath(context, path)

    internal fun sha256File(file: File): String? = SafMirrorStore.sha256File(file)

    /**
     * Imports a SAF document tree into a bounded local workspace mirror with SHA-256 baseline.
     * Throws [SafPermissionRevokedException] without wiping previously mirrored files if URI
     * permission was revoked.
     */
    fun importTree(
        context: Context,
        treeUri: Uri,
        access: SafTreeAccess = AndroidSafTreeAccess(context.contentResolver),
        maxFiles: Int = MAX_MIRROR_FILES,
        maxTotalBytes: Long = MAX_MIRROR_TOTAL_BYTES,
        maxSingleFileBytes: Long = MAX_MIRROR_SINGLE_FILE_BYTES,
    ): ImportReport = synchronized(mirrorWriteLock) {
        val mirrorId = SafMirrorStore.sha256Hex(treeUri.toString().toByteArray(Charsets.UTF_8)).take(24)
        val mirrorRoot = File(File(context.filesDir, MIRROR_ROOT_DIR), mirrorId)
        mirrorRoot.mkdirs()

        val baselines = mutableMapOf<String, MirrorFileBaseline>()
        val importedPaths = mutableSetOf<String>()
        var importedFiles = 0
        var totalBytes = 0L
        var skippedSecrets = 0
        var skippedTrees = 0
        var truncated = false

        fun walk(parentDocId: String, relPrefix: String, depth: Int) {
            if (depth > MAX_MIRROR_DEPTH) {
                truncated = true
                return
            }
            val children = try {
                access.listChildren(treeUri, parentDocId)
            } catch (err: SecurityException) {
                throw if (err is SafPermissionRevokedException) {
                    err
                } else {
                    DocumentsContractTreeAccess.permissionRevoked(treeUri, err)
                }
            }
            for (child in children) {
                val safeName = child.name.trim()
                if (!SafPathPolicy.isSafeChildName(safeName)) {
                    skippedSecrets++
                    continue
                }
                val relPath = if (relPrefix.isEmpty()) safeName else "$relPrefix/$safeName"
                if (child.isDirectory) {
                    if (safeName.lowercase(Locale.ROOT) in SKIPPED_TREE_DIRS) {
                        skippedTrees++
                        continue
                    }
                    if (isForbiddenSecretPath(relPath)) {
                        skippedSecrets++
                        continue
                    }
                    walk(child.documentId, relPath, depth + 1)
                    continue
                }
                if (isForbiddenSecretPath(relPath)) {
                    skippedSecrets++
                    continue
                }
                if (importedFiles >= maxFiles) {
                    truncated = true
                    return
                }
                if (child.sizeBytes > maxSingleFileBytes) {
                    truncated = true
                    continue
                }
                val target = resolveConfinedFile(mirrorRoot, relPath)
                if (target == null) {
                    skippedSecrets++
                    continue
                }
                val remaining = maxTotalBytes - totalBytes
                if (remaining < 0L) {
                    truncated = true
                    return
                }
                val fileCap = minOf(maxSingleFileBytes, remaining)
                val input = try {
                    access.openInput(treeUri, child.documentId)
                } catch (err: SecurityException) {
                    throw if (err is SafPermissionRevokedException) {
                        err
                    } else {
                        DocumentsContractTreeAccess.permissionRevoked(treeUri, err)
                    }
                } ?: continue
                when (val written = SafMirrorStore.streamToFileAtomicWithSha256(input, target, fileCap)) {
                    is SafMirrorStore.StreamWriteResult.Ok -> {
                        importedFiles++
                        totalBytes += written.bytesWritten
                        importedPaths.add(relPath)
                        baselines[relPath] = MirrorFileBaseline(
                            sha256 = written.sha256,
                            lastModifiedMs = child.lastModifiedMs,
                            sizeBytes = written.bytesWritten,
                            documentId = child.documentId,
                        )
                    }
                    is SafMirrorStore.StreamWriteResult.Failed -> {
                        if (written.kind == SafMirrorStore.StreamWriteFailure.SIZE_LIMIT_EXCEEDED) {
                            truncated = true
                        }
                    }
                }
            }
        }

        val rootDocId = try {
            access.rootDocumentId(treeUri)
        } catch (err: SecurityException) {
            throw if (err is SafPermissionRevokedException) {
                err
            } else {
                DocumentsContractTreeAccess.permissionRevoked(treeUri, err)
            }
        }
        walk(rootDocId, "", 0)

        SafMirrorStore.pruneRemovedMirrorFiles(mirrorRoot, importedPaths)
        SafMirrorStore.saveMirrorState(
            context,
            MirrorState(
                mirrorId = mirrorId,
                treeUri = treeUri.toString(),
                mirrorPath = mirrorRoot.absolutePath,
                files = baselines,
            ),
        )
        ImportReport(
            mirrorPath = mirrorRoot.absolutePath,
            treeUri = treeUri.toString(),
            importedFiles = importedFiles,
            totalBytes = totalBytes,
            skippedSecretFiles = skippedSecrets,
            skippedTreeEntries = skippedTrees,
            truncatedByLimits = truncated,
        )
    }

    /**
     * Synchronizes local edits, creations, and deletions inside [mirrorPath] back to its SAF tree
     * using SHA-256 baseline verification and rolling back partial remote creations on failure.
     */
    fun syncMirrorToSaf(
        context: Context,
        mirrorPath: String,
        access: SafTreeAccess = AndroidSafTreeAccess(context.contentResolver),
    ): SyncReport = synchronized(mirrorWriteLock) {
        syncMirrorToSafLocked(context, mirrorPath, access)
    }

    private fun syncMirrorToSafLocked(
        context: Context,
        mirrorPath: String,
        access: SafTreeAccess,
    ): SyncReport = SafMirrorSyncEngine.syncMirrorToSafLocked(
        context = context,
        mirrorPath = mirrorPath,
        access = access,
        isForbiddenSecret = ::isForbiddenSecretPath,
    )

    fun syncAllMirrors(
        context: Context,
        access: SafTreeAccess = AndroidSafTreeAccess(context.contentResolver),
    ): List<SyncReport> = synchronized(mirrorWriteLock) {
        SafMirrorStore.loadAllMirrorStates(context).map { state ->
            syncMirrorToSafLocked(context, state.mirrorPath, access)
        }
    }

    fun findMirrorForTreeUri(context: Context, treeUri: String): String? =
        SafMirrorStore.loadAllMirrorStates(context).firstOrNull { it.treeUri == treeUri }?.mirrorPath

    fun pruneStaleTermuxStaging(context: Context, maxAgeMs: Long = 6L * 60L * 60L * 1000L) =
        SafTermuxStager.pruneStaleTermuxStaging(context, maxAgeMs)

    fun stageForTermux(
        context: Context,
        sourceWorkDir: File,
        stagingBaseOverride: File? = null,
    ): TermuxStageSession? = SafTermuxStager.stageForTermux(
        context = context,
        sourceWorkDir = sourceWorkDir,
        stagingBaseOverride = stagingBaseOverride,
        isForbiddenSecret = ::isForbiddenSecretPath,
    )

    fun syncBackFromTermux(
        context: Context,
        session: TermuxStageSession,
        access: SafTreeAccess? = null,
    ): SyncReport = synchronized(mirrorWriteLock) {
        SafTermuxStager.syncBackFromTermuxLocked(
            context = context,
            session = session,
            access = access,
            isForbiddenSecret = ::isForbiddenSecretPath,
            syncMirrorToSafLocked = ::syncMirrorToSafLocked,
        )
    }
}
