package dev.bistre.bistre_app

import android.content.ContentResolver
import android.content.Context
import android.net.Uri
import android.provider.DocumentsContract
import android.system.Os
import android.system.OsConstants
import android.util.AtomicFile
import android.util.Log
import android.webkit.MimeTypeMap
import org.json.JSONObject
import java.io.File
import java.io.InputStream
import java.io.OutputStream
import java.nio.file.Files
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID

/**
 * Bounded Storage Access Framework (SAF) workspace mirror with explicit SHA-256 baseline
 * conflict-checked sync-back, shared Rust secret-path filtering, symlink rejection, and
 * Termux-accessible external staging (`3C-P0-1`, `A-016`).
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
    val SKIPPED_TREE_DIRS: Set<String> = setOf(
        ".git",
        "node_modules",
        "target",
        "build",
        ".gradle",
        ".dart_tool",
        ".idea",
        "__pycache__",
        ".venv",
        "venv",
        ".next",
        "dist",
    )

    private val FORBIDDEN_SECRET_DIRS: Set<String> = setOf(
        ".ssh",
        ".gnupg",
        ".aws",
        ".kube",
        ".docker",
    )

    private val FORBIDDEN_SECRET_FILES: Set<String> = setOf(
        ".env",
        ".envrc",
        ".gitmodules",
        "vault.bin",
        "id_rsa",
        "id_ed25519",
        "id_ecdsa",
        "id_dsa",
        ".npmrc",
        ".netrc",
        ".pypirc",
        "kubeconfig",
        "minisign.key",
        "key.properties",
        "secrets.yaml",
        "secrets.yml",
        "secrets.json",
        "credentials.json",
        ".htpasswd",
    )

    private val FORBIDDEN_SECRET_EXTENSIONS: Set<String> = setOf(
        "pem",
        "key",
        "p12",
        "pfx",
        "jks",
        "keystore",
        "kdbx",
    )

    private val FORBIDDEN_SHORT_NAME_PREFIXES: List<String> = listOf(
        "env", "envrc", "git", "gitmod", "ssh", "gnupg", "aws", "kube", "docker", "cred", "secret",
        "vault", "bistre", "id_rsa", "id_ed2", "id_ecd", "id_dsa", "npmrc", "netrc", "pypirc",
        "minisi", "key", "hooks", "config", "htpass",
    )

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

    @Volatile
    internal var nativeSecretCheckOverride: ((String) -> Boolean)? = null

    @Volatile
    private var nativeLibAvailable: Boolean = false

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
        return isForbiddenSecretPathKotlinParity(rawPath)
    }

    /** Exact Kotlin parity mirror of `crates/bistre-core/src/tools/secret_paths.rs::is_forbidden_secret_path`. */
    internal fun isForbiddenSecretPathKotlinParity(raw: String): Boolean {
        val trimmed = raw.trim()
        if (trimmed.isEmpty()) return false
        if (trimmed.indexOf('\u0000') >= 0 ||
            trimmed.startsWith("/") ||
            trimmed.startsWith("\\") ||
            isWindowsUncOrDrivePrefix(trimmed)
        ) {
            return true
        }
        val slashNorm = trimmed.replace('\\', '/')
        val cleanSegments = mutableListOf<String>()
        for (seg in slashNorm.split('/')) {
            if (seg.isEmpty() || seg == ".") continue
            if (seg == ".." || seg.contains(':') || isWindowsReservedDeviceName(seg)) {
                return true
            }
            val winClean = seg.trimEnd('.', ' ').lowercase(Locale.ROOT)
            if (winClean.isEmpty() || winClean == "..") return true
            if (isSuspiciousShortName(winClean) || winClean in FORBIDDEN_SECRET_DIRS) {
                return true
            }
            cleanSegments.add(winClean)
        }
        if (cleanSegments.isEmpty()) return false
        for (i in cleanSegments.indices) {
            if (cleanSegments[i] == ".git") {
                val next = cleanSegments.getOrNull(i + 1)
                if (next == "hooks" || next == "config") return true
            }
        }
        return cleanSegments.any { isForbiddenFilename(it) }
    }

    private fun isWindowsUncOrDrivePrefix(trimmed: String): Boolean {
        if (trimmed.startsWith("\\\\") || trimmed.startsWith("//")) return true
        return trimmed.length >= 2 && trimmed[0].isLetter() && trimmed[1] == ':'
    }

    private fun isWindowsReservedDeviceName(segment: String): Boolean {
        val beforeAds = segment.substringBefore(':')
        val cleaned = beforeAds.trim().trimEnd('.', ' ')
        val stem = cleaned.substringBefore('.')
        val upper = stem.uppercase(Locale.ROOT)
        if (upper == "CON" || upper == "PRN" || upper == "AUX" || upper == "NUL") {
            return true
        }
        val rest = when {
            upper.startsWith("COM") -> upper.removePrefix("COM")
            upper.startsWith("LPT") -> upper.removePrefix("LPT")
            else -> return false
        }
        return rest.length == 1 && rest[0] in '0'..'9'
    }

    private fun isSuspiciousShortName(winCleanLower: String): Boolean {
        val base = winCleanLower.substringBefore('.')
        val tilde = base.indexOf('~')
        if (tilde < 0) return false
        val prefix = base.substring(0, tilde)
        val digits = base.substring(tilde + 1)
        if (digits.isEmpty() || !digits.all { it in '0'..'9' }) return false
        val cleanPrefix = prefix.trimStart('.')
        return cleanPrefix.length >= 3 && FORBIDDEN_SHORT_NAME_PREFIXES.any { p ->
            p.startsWith(cleanPrefix) || cleanPrefix.startsWith(p)
        }
    }

    private fun isForbiddenFilename(winCleanLower: String): Boolean {
        if (winCleanLower in FORBIDDEN_SECRET_FILES ||
            winCleanLower.startsWith(".env.") ||
            winCleanLower.startsWith(".envrc.") ||
            winCleanLower.startsWith("bistre_vault") ||
            winCleanLower.startsWith("bistre.sqlite") ||
            winCleanLower.startsWith("bistre.db")
        ) {
            return true
        }
        val dot = winCleanLower.lastIndexOf('.')
        if (dot > 0 && dot < winCleanLower.length - 1) {
            val ext = winCleanLower.substring(dot + 1)
            if (ext in FORBIDDEN_SECRET_EXTENSIONS) return true
        }
        return false
    }

    @Volatile
    internal var symlinkDetectorOverride: ((File) -> Boolean)? = null

    /** Returns `true` if [file] is a POSIX symlink (checked via `Os.lstat`, fallback `Files.isSymbolicLink`). */
    fun isSymlink(file: File): Boolean {
        symlinkDetectorOverride?.let { return it(file) }
        try {
            val st = Os.lstat(file.path)
            return OsConstants.S_ISLNK(st.st_mode)
        } catch (_: Throwable) {
            // Fall through to java.nio.file check for JVM/Robolectric unit tests or missing files.
        }
        return runCatching { Files.isSymbolicLink(file.toPath()) }.getOrDefault(false)
    }

    /**
     * Resolves [relPath] strictly inside [root], rejecting secret paths, skipped trees, symlinks
     * along any ancestor or target, and canonical-path escapes.
     */
    fun resolveConfinedFile(root: File, relPath: String): File? {
        val norm = normalizeRelPath(relPath) ?: return null
        if (isForbiddenSecretPath(norm)) return null
        val segments = norm.split('/')
        if (segments.any { it.lowercase(Locale.ROOT) in SKIPPED_TREE_DIRS }) return null
        val canonRoot = runCatching { root.canonicalFile }.getOrNull() ?: return null
        if (isSymlink(root)) return null
        var cur = canonRoot
        for (seg in segments) {
            if (seg.isEmpty() || seg == "." || seg == "..") return null
            cur = File(cur, seg)
            if (isSymlink(cur)) return null
        }
        val canonTarget = runCatching { cur.canonicalFile }.getOrNull() ?: return null
        val prefix = canonRoot.path.trimEnd(File.separatorChar) + File.separatorChar
        if (!canonTarget.path.startsWith(prefix)) return null
        return cur
    }

    fun normalizeRelPath(raw: String): String? {
        val trimmed = raw.trim().replace('\\', '/')
        if (trimmed.isEmpty() || trimmed.startsWith("/") || trimmed.contains('\u0000')) return null
        val parts = trimmed.split('/').filter { it.isNotEmpty() && it != "." }
        if (parts.isEmpty() || parts.any { it == ".." }) return null
        return parts.joinToString("/")
    }

    /** Returns `true` when [path] points inside private app-only storage that Termux's UID cannot read. */
    fun isPrivateAppPath(context: Context, path: String): Boolean {
        val clean = path.trim()
        if (clean.isEmpty()) return false
        val canonical = runCatching { File(clean).canonicalPath }.getOrDefault(clean)
        val privateRoots = listOfNotNull(
            runCatching { context.filesDir.canonicalPath }.getOrNull(),
            runCatching { context.cacheDir.canonicalPath }.getOrNull(),
            runCatching { context.noBackupFilesDir.canonicalPath }.getOrNull(),
        )
        for (root in privateRoots) {
            val prefix = root.trimEnd(File.separatorChar) + File.separatorChar
            if (canonical == root || canonical.startsWith(prefix)) return true
        }
        val normalized = clean.replace('\\', '/')
        return normalized.startsWith("/data/user/") ||
            normalized.startsWith("/data/data/${context.packageName}/")
    }

    /** Imports a SAF document tree into a bounded local workspace mirror with SHA-256 baseline. */
    fun importTree(
        context: Context,
        treeUri: Uri,
        access: SafTreeAccess = AndroidSafTreeAccess(context.contentResolver),
        maxFiles: Int = MAX_MIRROR_FILES,
        maxTotalBytes: Long = MAX_MIRROR_TOTAL_BYTES,
        maxSingleFileBytes: Long = MAX_MIRROR_SINGLE_FILE_BYTES,
    ): ImportReport {
        val mirrorId = sha256Hex(treeUri.toString().toByteArray(Charsets.UTF_8)).take(24)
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
            val children = access.listChildren(treeUri, parentDocId)
            for (child in children) {
                val safeName = child.name.trim()
                if (safeName.isEmpty() || safeName == "." || safeName == ".." ||
                    safeName.contains('/') || safeName.contains('\\')
                ) {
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
                val input = access.openInput(treeUri, child.documentId) ?: continue
                target.parentFile?.mkdirs()
                val written = streamToFileWithSha256(input, target, fileCap)
                if (written == null) {
                    runCatching { target.delete() }
                    truncated = true
                    continue
                }
                importedFiles++
                totalBytes += written.second
                importedPaths.add(relPath)
                baselines[relPath] = MirrorFileBaseline(
                    sha256 = written.first,
                    lastModifiedMs = child.lastModifiedMs,
                    sizeBytes = written.second,
                    documentId = child.documentId,
                )
            }
        }

        val rootDocId = access.rootDocumentId(treeUri)
        walk(rootDocId, "", 0)

        pruneRemovedMirrorFiles(mirrorRoot, importedPaths)
        saveMirrorState(
            context,
            MirrorState(
                mirrorId = mirrorId,
                treeUri = treeUri.toString(),
                mirrorPath = mirrorRoot.absolutePath,
                files = baselines,
            ),
        )
        return ImportReport(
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
     * using SHA-256 baseline verification (handling `0` / unreliable provider timestamps cleanly)
     * and recording conflicts without silently overwriting remote edits.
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
    ): SyncReport {
        val state = findMirrorStateByPath(context, mirrorPath)
            ?: return SyncReport(mirrorPath = mirrorPath, error = "mirror_not_found")
        val mirrorRoot = File(state.mirrorPath)
        if (!mirrorRoot.isDirectory || isSymlink(mirrorRoot)) {
            return SyncReport(mirrorPath = mirrorPath, error = "mirror_root_unavailable")
        }
        val treeUri = Uri.parse(state.treeUri)
        val localFiles = scanLocalFiles(mirrorRoot)
        val remoteIndex = indexRemoteTree(treeUri, access)
        val conflicts = mutableListOf<SyncConflict>()
        var created = 0
        var updated = 0
        var deleted = 0
        var skipped = 0

        val allPaths = (localFiles.keys + state.files.keys).sorted()
        for (relPath in allPaths) {
            if (isForbiddenSecretPath(relPath)) {
                skipped++
                continue
            }
            val localFile = localFiles[relPath]
            val baseline = state.files[relPath]
            val remoteEntry = remoteIndex.files[relPath]

            if (localFile != null && baseline == null) {
                val localHash = sha256File(localFile) ?: continue
                if (remoteEntry != null) {
                    val remoteHash = hashRemoteDocument(treeUri, remoteEntry.documentId, access)
                    if (remoteHash == localHash) {
                        state.files[relPath] = MirrorFileBaseline(
                            sha256 = localHash,
                            lastModifiedMs = remoteEntry.lastModifiedMs,
                            sizeBytes = localFile.length(),
                            documentId = remoteEntry.documentId,
                        )
                        skipped++
                    } else {
                        conflicts.add(SyncConflict(relPath, "created_locally_and_remotely"))
                    }
                    continue
                }
                val docId = createRemoteFileWithParents(treeUri, relPath, remoteIndex, access)
                if (docId == null || !writeFileToRemote(treeUri, docId, localFile, access)) {
                    conflicts.add(SyncConflict(relPath, "remote_create_failed"))
                    continue
                }
                created++
                state.files[relPath] = MirrorFileBaseline(
                    sha256 = localHash,
                    lastModifiedMs = 0L,
                    sizeBytes = localFile.length(),
                    documentId = docId,
                )
            } else if (localFile != null && baseline != null) {
                val localHash = sha256File(localFile) ?: continue
                if (localHash == baseline.sha256) {
                    skipped++
                    continue
                }
                if (remoteEntry == null) {
                    conflicts.add(SyncConflict(relPath, "modified_locally_deleted_remotely"))
                    continue
                }
                val remoteHash = hashRemoteDocument(treeUri, remoteEntry.documentId, access)
                if (remoteHash == null) {
                    conflicts.add(SyncConflict(relPath, "remote_unreadable"))
                    continue
                }
                if (remoteHash != baseline.sha256 && remoteHash != localHash) {
                    conflicts.add(SyncConflict(relPath, "modified_both_sides"))
                    continue
                }
                if (remoteHash != localHash &&
                    !writeFileToRemote(treeUri, remoteEntry.documentId, localFile, access)
                ) {
                    conflicts.add(SyncConflict(relPath, "remote_write_failed"))
                    continue
                }
                updated++
                state.files[relPath] = MirrorFileBaseline(
                    sha256 = localHash,
                    lastModifiedMs = remoteEntry.lastModifiedMs,
                    sizeBytes = localFile.length(),
                    documentId = remoteEntry.documentId,
                )
            } else if (localFile == null && baseline != null) {
                if (remoteEntry == null) {
                    state.files.remove(relPath)
                    continue
                }
                val remoteHash = hashRemoteDocument(treeUri, remoteEntry.documentId, access)
                if (remoteHash == null || remoteHash != baseline.sha256) {
                    conflicts.add(SyncConflict(relPath, "deleted_locally_modified_remotely"))
                    continue
                }
                if (access.deleteDocument(treeUri, remoteEntry.documentId)) {
                    state.files.remove(relPath)
                    deleted++
                } else {
                    conflicts.add(SyncConflict(relPath, "remote_delete_failed"))
                }
            }
        }

        saveMirrorState(context, state)
        return SyncReport(
            mirrorPath = state.mirrorPath,
            createdCount = created,
            updatedCount = updated,
            deletedCount = deleted,
            skippedCount = skipped,
            conflicts = conflicts,
        )
    }

    /** Syncs every registered SAF mirror (called on lifecycle pause/stop or explicit sync-all). */
    fun syncAllMirrors(
        context: Context,
        access: SafTreeAccess = AndroidSafTreeAccess(context.contentResolver),
    ): List<SyncReport> = synchronized(mirrorWriteLock) {
        loadAllMirrorStates(context).map { state ->
            syncMirrorToSafLocked(context, state.mirrorPath, access)
        }
    }

    fun findMirrorForTreeUri(context: Context, treeUri: String): String? =
        loadAllMirrorStates(context).firstOrNull { it.treeUri == treeUri }?.mirrorPath

    fun mirrorStatusSummary(context: Context): List<Map<String, Any>> =
        loadAllMirrorStates(context).map { state ->
            mapOf(
                "mirrorId" to state.mirrorId,
                "treeUri" to state.treeUri,
                "mirrorPath" to state.mirrorPath,
                "trackedFiles" to state.files.size,
            )
        }

    /** Deletes orphaned Termux staging folders older than [maxAgeMs] (`A-016`). */
    fun pruneStaleTermuxStaging(context: Context, maxAgeMs: Long = 6L * 60L * 60L * 1000L) {
        val base = context.getExternalFilesDir(TERMUX_STAGING_DIR) ?: return
        if (!base.isDirectory) return
        val cutoff = System.currentTimeMillis() - maxAgeMs
        base.listFiles()?.forEach { child ->
            if (child.name.startsWith("run-") && child.lastModified() < cutoff) {
                runCatching { child.deleteRecursively() }
            }
        }
    }

    /**
     * Stages a private app workspace (such as a SAF mirror in `filesDir`) into a Termux-accessible
     * external staging directory (`A-016`), excluding secret paths, heavy trees, and symlinks.
     */
    fun stageForTermux(
        context: Context,
        sourceWorkDir: File,
        stagingBaseOverride: File? = null,
    ): TermuxStageSession? {
        if (!sourceWorkDir.isDirectory || isSymlink(sourceWorkDir)) return null
        val stagingBase = stagingBaseOverride ?: context.getExternalFilesDir(TERMUX_STAGING_DIR)
            ?: return null
        if (!stagingBase.exists() && !stagingBase.mkdirs()) return null
        val stagedDir = File(stagingBase, "run-${UUID.randomUUID()}")
        if (!stagedDir.mkdirs()) return null

        val sourceFiles = scanLocalFiles(sourceWorkDir)
        val baseline = mutableMapOf<String, String>()
        var totalBytes = 0L
        var count = 0
        for ((relPath, srcFile) in sourceFiles) {
            if (isForbiddenSecretPath(relPath)) continue
            if (count >= MAX_MIRROR_FILES) break
            val dstFile = resolveConfinedFile(stagedDir, relPath) ?: continue
            dstFile.parentFile?.mkdirs()
            val remaining = MAX_MIRROR_TOTAL_BYTES - totalBytes
            if (remaining < 0L) break
            val written = srcFile.inputStream().use { input ->
                streamToFileWithSha256(input, dstFile, minOf(MAX_MIRROR_SINGLE_FILE_BYTES, remaining))
            } ?: continue
            baseline[relPath] = written.first
            totalBytes += written.second
            count++
        }
        return TermuxStageSession(
            sourceDir = sourceWorkDir,
            stagedDir = stagedDir,
            baselineHashes = baseline,
        )
    }

    /**
     * Copies Termux mutations from [session.stagedDir] back into [session.sourceDir] with
     * SHA-256 baseline conflict checks, secret-path exclusion, symlink rejection, and optional
     * SAF mirror sync-back, always deleting the transient staging folder afterwards (`A-016`).
     */
    fun syncBackFromTermux(
        context: Context,
        session: TermuxStageSession,
        access: SafTreeAccess? = null,
    ): SyncReport = synchronized(mirrorWriteLock) {
        syncBackFromTermuxLocked(context, session, access)
    }

    private fun syncBackFromTermuxLocked(
        context: Context,
        session: TermuxStageSession,
        access: SafTreeAccess?,
    ): SyncReport {
        val conflicts = mutableListOf<SyncConflict>()
        var created = 0
        var updated = 0
        var deleted = 0
        var skipped = 0
        try {
            val stagedFiles = scanLocalFiles(session.stagedDir)
            val allPaths = (stagedFiles.keys + session.baselineHashes.keys).sorted()
            for (relPath in allPaths) {
                if (isForbiddenSecretPath(relPath)) {
                    skipped++
                    continue
                }
                val stagedFile = stagedFiles[relPath]
                val baseHash = session.baselineHashes[relPath]
                val targetFile = resolveConfinedFile(session.sourceDir, relPath)
                if (targetFile == null) {
                    conflicts.add(SyncConflict(relPath, "target_path_rejected"))
                    continue
                }
                if (stagedFile != null && baseHash == null) {
                    val stagedHash = sha256File(stagedFile) ?: continue
                    if (targetFile.exists()) {
                        val targetHash = sha256File(targetFile)
                        if (targetHash != stagedHash) {
                            conflicts.add(SyncConflict(relPath, "created_in_termux_and_mirror"))
                        }
                        continue
                    }
                    targetFile.parentFile?.mkdirs()
                    if (copyFileBounded(stagedFile, targetFile, MAX_MIRROR_SINGLE_FILE_BYTES)) {
                        created++
                    } else {
                        conflicts.add(SyncConflict(relPath, "staged_copy_failed"))
                    }
                } else if (stagedFile != null && baseHash != null) {
                    val stagedHash = sha256File(stagedFile) ?: continue
                    if (stagedHash == baseHash) {
                        skipped++
                        continue
                    }
                    val currentSourceHash = if (targetFile.isFile) sha256File(targetFile) else null
                    if (currentSourceHash != baseHash && currentSourceHash != stagedHash) {
                        conflicts.add(SyncConflict(relPath, "modified_in_termux_and_mirror"))
                        continue
                    }
                    targetFile.parentFile?.mkdirs()
                    if (copyFileBounded(stagedFile, targetFile, MAX_MIRROR_SINGLE_FILE_BYTES)) {
                        updated++
                    } else {
                        conflicts.add(SyncConflict(relPath, "staged_copy_failed"))
                    }
                } else if (stagedFile == null && baseHash != null) {
                    if (!targetFile.exists()) continue
                    val currentSourceHash = sha256File(targetFile)
                    if (currentSourceHash != baseHash) {
                        conflicts.add(SyncConflict(relPath, "deleted_in_termux_modified_in_mirror"))
                        continue
                    }
                    if (targetFile.delete()) deleted++
                }
            }
            if (findMirrorStateByPath(context, session.sourceDir.absolutePath) != null) {
                val safSync = syncMirrorToSafLocked(
                    context,
                    session.sourceDir.absolutePath,
                    access ?: AndroidSafTreeAccess(context.contentResolver),
                )
                conflicts.addAll(safSync.conflicts)
            }
        } finally {
            runCatching { session.stagedDir.deleteRecursively() }
        }
        return SyncReport(
            mirrorPath = session.sourceDir.absolutePath,
            createdCount = created,
            updatedCount = updated,
            deletedCount = deleted,
            skippedCount = skipped,
            conflicts = conflicts,
        )
    }

    private data class RemoteTreeIndex(
        val rootDocId: String,
        val dirs: MutableMap<String, String>,
        val files: MutableMap<String, RemoteDocumentEntry>,
    )

    private fun indexRemoteTree(treeUri: Uri, access: SafTreeAccess): RemoteTreeIndex {
        val rootDocId = access.rootDocumentId(treeUri)
        val dirs = mutableMapOf("" to rootDocId)
        val files = mutableMapOf<String, RemoteDocumentEntry>()
        fun walk(parentId: String, prefix: String, depth: Int) {
            if (depth > MAX_MIRROR_DEPTH) return
            for (child in access.listChildren(treeUri, parentId)) {
                val name = child.name.trim()
                if (name.isEmpty() || name == "." || name == ".." || name.contains('/') || name.contains('\\')) {
                    continue
                }
                val rel = if (prefix.isEmpty()) name else "$prefix/$name"
                if (child.isDirectory) {
                    if (name.lowercase(Locale.ROOT) in SKIPPED_TREE_DIRS) continue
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
        access: SafTreeAccess,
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

    private fun scanLocalFiles(root: File): Map<String, File> {
        val out = linkedMapOf<String, File>()
        if (!root.isDirectory || isSymlink(root)) return out
        var totalBytes = 0L
        fun walk(dir: File, prefix: String, depth: Int) {
            if (depth > MAX_MIRROR_DEPTH || out.size >= MAX_MIRROR_FILES) return
            val children = dir.listFiles()?.sortedBy { it.name } ?: return
            for (child in children) {
                if (out.size >= MAX_MIRROR_FILES) return
                if (isSymlink(child)) continue
                val rel = if (prefix.isEmpty()) child.name else "$prefix/${child.name}"
                if (child.isDirectory) {
                    if (child.name.lowercase(Locale.ROOT) in SKIPPED_TREE_DIRS) continue
                    if (isForbiddenSecretPath(rel)) continue
                    walk(child, rel, depth + 1)
                } else if (child.isFile) {
                    if (isForbiddenSecretPath(rel)) continue
                    val len = child.length()
                    if (len > MAX_MIRROR_SINGLE_FILE_BYTES || totalBytes + len > MAX_MIRROR_TOTAL_BYTES) {
                        continue
                    }
                    totalBytes += len
                    out[rel] = child
                }
            }
        }
        walk(root, "", 0)
        return out
    }

    private fun pruneRemovedMirrorFiles(mirrorRoot: File, keepRelPaths: Set<String>) {
        fun walk(dir: File, prefix: String, depth: Int) {
            if (depth > MAX_MIRROR_DEPTH || isSymlink(dir)) return
            val children = dir.listFiles() ?: return
            for (child in children) {
                val rel = if (prefix.isEmpty()) child.name else "$prefix/${child.name}"
                if (isSymlink(child)) {
                    runCatching { child.delete() }
                } else if (child.isDirectory) {
                    walk(child, rel, depth + 1)
                    if (child.listFiles().isNullOrEmpty()) runCatching { child.delete() }
                } else if (rel !in keepRelPaths) {
                    runCatching { child.delete() }
                }
            }
        }
        walk(mirrorRoot, "", 0)
    }

    private fun streamToFileWithSha256(
        input: InputStream,
        dest: File,
        maxBytes: Long,
    ): Pair<String, Long>? {
        val digest = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(32 * 1024)
        var total = 0L
        return try {
            input.use { src ->
                dest.outputStream().use { out ->
                    while (true) {
                        val n = src.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > maxBytes) return null
                        digest.update(buf, 0, n)
                        out.write(buf, 0, n)
                    }
                }
            }
            bytesToHex(digest.digest()) to total
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF mirror write failed: ${err.message}")
            null
        }
    }

    private fun copyFileBounded(src: File, dst: File, maxBytes: Long): Boolean {
        if (isSymlink(src) || isSymlink(dst)) return false
        return runCatching {
            src.inputStream().use { input ->
                streamToFileWithSha256(input, dst, maxBytes) != null
            }
        }.getOrDefault(false)
    }

    private fun writeFileToRemote(
        treeUri: Uri,
        documentId: String,
        localFile: File,
        access: SafTreeAccess,
    ): Boolean {
        val out = access.openOutputTruncate(treeUri, documentId) ?: return false
        return runCatching {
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
        }.getOrDefault(false)
    }

    private fun hashRemoteDocument(
        treeUri: Uri,
        documentId: String,
        access: SafTreeAccess,
    ): String? {
        val input = access.openInput(treeUri, documentId) ?: return null
        return runCatching {
            val digest = MessageDigest.getInstance("SHA-256")
            val buf = ByteArray(32 * 1024)
            var total = 0L
            input.use { src ->
                while (true) {
                    val n = src.read(buf)
                    if (n < 0) break
                    total += n
                    if (total > MAX_MIRROR_SINGLE_FILE_BYTES) return null
                    digest.update(buf, 0, n)
                }
            }
            bytesToHex(digest.digest())
        }.getOrNull()
    }

    internal fun sha256File(file: File): String? {
        if (!file.isFile || isSymlink(file)) return null
        return runCatching {
            val digest = MessageDigest.getInstance("SHA-256")
            val buf = ByteArray(32 * 1024)
            file.inputStream().use { src ->
                while (true) {
                    val n = src.read(buf)
                    if (n < 0) break
                    digest.update(buf, 0, n)
                }
            }
            bytesToHex(digest.digest())
        }.getOrNull()
    }

    private fun sha256Hex(bytes: ByteArray): String =
        bytesToHex(MessageDigest.getInstance("SHA-256").digest(bytes))

    private fun bytesToHex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it) }

    private fun metaDir(context: Context): File =
        File(context.filesDir, MIRROR_META_DIR).apply { mkdirs() }

    private fun saveMirrorState(context: Context, state: MirrorState) {
        val filesObj = JSONObject()
        for ((rel, entry) in state.files) {
            filesObj.put(
                rel,
                JSONObject().apply {
                    put("sha256", entry.sha256)
                    put("lastModifiedMs", entry.lastModifiedMs)
                    put("sizeBytes", entry.sizeBytes)
                    if (entry.documentId != null) put("documentId", entry.documentId)
                },
            )
        }
        val rootObj = JSONObject().apply {
            put("mirrorId", state.mirrorId)
            put("treeUri", state.treeUri)
            put("mirrorPath", state.mirrorPath)
            put("files", filesObj)
        }
        val target = AtomicFile(File(metaDir(context), "${state.mirrorId}.json"))
        val out = target.startWrite()
        try {
            out.write(rootObj.toString().toByteArray(Charsets.UTF_8))
            target.finishWrite(out)
        } catch (err: Throwable) {
            target.failWrite(out)
            Log.w("Bistre", "failed to save SAF mirror metadata: ${err.message}")
        }
    }

    private fun loadAllMirrorStates(context: Context): List<MirrorState> {
        val dir = File(context.filesDir, MIRROR_META_DIR)
        if (!dir.isDirectory) return emptyList()
        return dir.listFiles()
            ?.filter { it.isFile && it.name.endsWith(".json") }
            ?.mapNotNull { parseMirrorState(it) }
            .orEmpty()
    }

    private fun findMirrorStateByPath(context: Context, mirrorPath: String): MirrorState? {
        val canonical = runCatching { File(mirrorPath).canonicalPath }.getOrDefault(mirrorPath)
        return loadAllMirrorStates(context).firstOrNull { state ->
            val stateCanon = runCatching { File(state.mirrorPath).canonicalPath }
                .getOrDefault(state.mirrorPath)
            state.mirrorPath == mirrorPath || stateCanon == canonical
        }
    }

    private fun parseMirrorState(file: File): MirrorState? = runCatching {
        val json = JSONObject(file.readText(Charsets.UTF_8))
        val filesJson = json.optJSONObject("files") ?: JSONObject()
        val files = mutableMapOf<String, MirrorFileBaseline>()
        val keys = filesJson.keys()
        while (keys.hasNext()) {
            val rel = keys.next()
            val item = filesJson.optJSONObject(rel) ?: continue
            files[rel] = MirrorFileBaseline(
                sha256 = item.optString("sha256", ""),
                lastModifiedMs = item.optLong("lastModifiedMs", 0L),
                sizeBytes = item.optLong("sizeBytes", 0L),
                documentId = item.optString("documentId", "").ifEmpty { null },
            )
        }
        MirrorState(
            mirrorId = json.getString("mirrorId"),
            treeUri = json.getString("treeUri"),
            mirrorPath = json.getString("mirrorPath"),
            files = files,
        )
    }.getOrNull()

    /** Real Android `DocumentsContract` implementation of [SafTreeAccess]. */
    class AndroidSafTreeAccess(private val resolver: ContentResolver) : SafTreeAccess {
        override fun rootDocumentId(treeUri: Uri): String =
            DocumentsContract.getTreeDocumentId(treeUri)

        override fun listChildren(treeUri: Uri, parentDocumentId: String): List<RemoteDocumentEntry> {
            val childUri = DocumentsContract.buildChildDocumentsUriUsingTree(treeUri, parentDocumentId)
            val projection = arrayOf(
                DocumentsContract.Document.COLUMN_DOCUMENT_ID,
                DocumentsContract.Document.COLUMN_DISPLAY_NAME,
                DocumentsContract.Document.COLUMN_MIME_TYPE,
                DocumentsContract.Document.COLUMN_LAST_MODIFIED,
                DocumentsContract.Document.COLUMN_SIZE,
            )
            val entries = mutableListOf<RemoteDocumentEntry>()
            runCatching {
                resolver.query(childUri, projection, null, null, null)?.use { c ->
                    while (c.moveToNext()) {
                        val docId = c.getString(0) ?: continue
                        val name = c.getString(1) ?: continue
                        val mime = c.getString(2).orEmpty()
                        val lastMod = if (c.isNull(3)) 0L else c.getLong(3)
                        val size = if (c.isNull(4)) 0L else c.getLong(4)
                        entries.add(
                            RemoteDocumentEntry(
                                documentId = docId,
                                name = name,
                                isDirectory = mime == DocumentsContract.Document.MIME_TYPE_DIR,
                                lastModifiedMs = lastMod,
                                sizeBytes = size,
                            ),
                        )
                    }
                }
            }
            return entries
        }

        override fun openInput(treeUri: Uri, documentId: String): InputStream? {
            val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
            return runCatching { resolver.openInputStream(docUri) }.getOrNull()
        }

        override fun openOutputTruncate(treeUri: Uri, documentId: String): OutputStream? {
            val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
            return runCatching { resolver.openOutputStream(docUri, "wt") }.getOrNull()
        }

        override fun createDirectory(
            treeUri: Uri,
            parentDocumentId: String,
            displayName: String,
        ): String? {
            val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocumentId)
            val created = runCatching {
                DocumentsContract.createDocument(
                    resolver,
                    parentUri,
                    DocumentsContract.Document.MIME_TYPE_DIR,
                    displayName,
                )
            }.getOrNull() ?: return null
            return runCatching { DocumentsContract.getDocumentId(created) }.getOrNull()
        }

        override fun createFile(
            treeUri: Uri,
            parentDocumentId: String,
            displayName: String,
            mimeType: String,
        ): String? {
            val parentUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, parentDocumentId)
            val created = runCatching {
                DocumentsContract.createDocument(resolver, parentUri, mimeType, displayName)
            }.getOrNull() ?: return null
            return runCatching { DocumentsContract.getDocumentId(created) }.getOrNull()
        }

        override fun deleteDocument(treeUri: Uri, documentId: String): Boolean {
            val docUri = DocumentsContract.buildDocumentUriUsingTree(treeUri, documentId)
            return runCatching { DocumentsContract.deleteDocument(resolver, docUri) }
                .getOrDefault(false)
        }
    }
}
