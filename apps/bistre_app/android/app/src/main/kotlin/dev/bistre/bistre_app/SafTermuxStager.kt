package dev.bistre.bistre_app

import android.content.Context
import android.util.Log
import java.io.File
import java.util.UUID

/**
 * Stages private app workspaces into a Termux-accessible external directory with secret-path
 * filtering, symlink rejection, atomic copy rollback, and SHA-256 baseline sync-back.
 */
internal object SafTermuxStager {
    fun pruneStaleTermuxStaging(context: Context, maxAgeMs: Long = 6L * 60L * 60L * 1000L) {
        val externalRoot = context.getExternalFilesDir(null) ?: return
        val base = File(externalRoot, SafWorkspaceMirror.TERMUX_STAGING_DIR)
        if (!base.isDirectory) return
        val cutoff = System.currentTimeMillis() - maxAgeMs
        base.listFiles()?.forEach { child ->
            if (child.name.startsWith("run-") && child.lastModified() < cutoff) {
                runCatching { child.deleteRecursively() }
            }
        }
    }

    fun stageForTermux(
        context: Context,
        sourceWorkDir: File,
        stagingBaseOverride: File? = null,
        isForbiddenSecret: (String) -> Boolean,
    ): SafWorkspaceMirror.TermuxStageSession? {
        if (!sourceWorkDir.isDirectory || SafPathPolicy.isSymlink(sourceWorkDir)) return null
        val stagingBase = stagingBaseOverride
            ?: context.getExternalFilesDir(SafWorkspaceMirror.TERMUX_STAGING_DIR)
            ?: return null
        if (!stagingBase.exists() && !stagingBase.mkdirs()) return null
        val stagedDir = File(stagingBase, "run-${UUID.randomUUID()}")
        if (!stagedDir.mkdirs()) return null

        try {
            val sourceFiles = SafMirrorStore.scanLocalFiles(sourceWorkDir, isForbiddenSecret)
            val baseline = mutableMapOf<String, String>()
            var totalBytes = 0L
            var count = 0
            for ((relPath, srcFile) in sourceFiles) {
                if (isForbiddenSecret(relPath)) continue
                if (count >= SafWorkspaceMirror.MAX_MIRROR_FILES) break
                val dstFile = SafPathPolicy.resolveConfinedFile(stagedDir, relPath, isForbiddenSecret)
                    ?: continue
                val remaining = SafWorkspaceMirror.MAX_MIRROR_TOTAL_BYTES - totalBytes
                if (remaining < 0L) break
                val written = srcFile.inputStream().use { input ->
                    SafMirrorStore.streamToFileAtomicWithSha256(
                        input,
                        dstFile,
                        minOf(SafWorkspaceMirror.MAX_MIRROR_SINGLE_FILE_BYTES, remaining),
                    )
                }
                if (written !is SafMirrorStore.StreamWriteResult.Ok) continue
                baseline[relPath] = written.sha256
                totalBytes += written.bytesWritten
                count++
            }
            return SafWorkspaceMirror.TermuxStageSession(
                sourceDir = sourceWorkDir,
                stagedDir = stagedDir,
                baselineHashes = baseline,
            )
        } catch (err: Throwable) {
            runCatching { stagedDir.deleteRecursively() }
            Log.w(
                "Bistre",
                "Termux workspace staging failed: ${err.javaClass.simpleName}: ${err.message}. " +
                    "Verify external app storage is mounted and retry.",
            )
            return null
        }
    }

    fun syncBackFromTermuxLocked(
        context: Context,
        session: SafWorkspaceMirror.TermuxStageSession,
        access: SafWorkspaceMirror.SafTreeAccess?,
        isForbiddenSecret: (String) -> Boolean,
        syncMirrorToSafLocked: (Context, String, SafWorkspaceMirror.SafTreeAccess) -> SafWorkspaceMirror.SyncReport,
    ): SafWorkspaceMirror.SyncReport {
        val conflicts = mutableListOf<SafWorkspaceMirror.SyncConflict>()
        var created = 0
        var updated = 0
        var deleted = 0
        var skipped = 0
        var safError: String? = null
        try {
            val stagedFiles = SafMirrorStore.scanLocalFiles(session.stagedDir, isForbiddenSecret)
            val allPaths = (stagedFiles.keys + session.baselineHashes.keys).sorted()
            for (relPath in allPaths) {
                if (isForbiddenSecret(relPath)) {
                    skipped++
                    continue
                }
                val stagedFile = stagedFiles[relPath]
                val baseHash = session.baselineHashes[relPath]
                val targetFile = SafPathPolicy.resolveConfinedFile(
                    session.sourceDir,
                    relPath,
                    isForbiddenSecret,
                )
                if (targetFile == null) {
                    conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "target_path_rejected"))
                    continue
                }
                if (stagedFile != null && baseHash == null) {
                    val stagedHash = SafMirrorStore.sha256File(stagedFile) ?: continue
                    if (targetFile.exists()) {
                        val targetHash = SafMirrorStore.sha256File(targetFile)
                        if (targetHash != stagedHash) {
                            conflicts.add(
                                SafWorkspaceMirror.SyncConflict(relPath, "created_in_termux_and_mirror"),
                            )
                        }
                        continue
                    }
                    if (SafMirrorStore.copyFileBoundedAtomic(
                            stagedFile,
                            targetFile,
                            SafWorkspaceMirror.MAX_MIRROR_SINGLE_FILE_BYTES,
                        )
                    ) {
                        created++
                    } else {
                        conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "staged_copy_failed"))
                    }
                } else if (stagedFile != null && baseHash != null) {
                    val stagedHash = SafMirrorStore.sha256File(stagedFile) ?: continue
                    if (stagedHash == baseHash) {
                        skipped++
                        continue
                    }
                    val currentSourceHash = if (targetFile.isFile) SafMirrorStore.sha256File(targetFile) else null
                    if (currentSourceHash != baseHash && currentSourceHash != stagedHash) {
                        conflicts.add(
                            SafWorkspaceMirror.SyncConflict(relPath, "modified_in_termux_and_mirror"),
                        )
                        continue
                    }
                    if (SafMirrorStore.copyFileBoundedAtomic(
                            stagedFile,
                            targetFile,
                            SafWorkspaceMirror.MAX_MIRROR_SINGLE_FILE_BYTES,
                        )
                    ) {
                        updated++
                    } else {
                        conflicts.add(SafWorkspaceMirror.SyncConflict(relPath, "staged_copy_failed"))
                    }
                } else if (stagedFile == null && baseHash != null) {
                    if (!targetFile.exists()) continue
                    val currentSourceHash = SafMirrorStore.sha256File(targetFile)
                    if (currentSourceHash != baseHash) {
                        conflicts.add(
                            SafWorkspaceMirror.SyncConflict(relPath, "deleted_in_termux_modified_in_mirror"),
                        )
                        continue
                    }
                    if (targetFile.delete()) deleted++
                }
            }
            if (SafMirrorStore.findMirrorStateByPath(context, session.sourceDir.absolutePath) != null) {
                val safSync = syncMirrorToSafLocked(
                    context,
                    session.sourceDir.absolutePath,
                    access ?: SafWorkspaceMirror.AndroidSafTreeAccess(context.contentResolver),
                )
                conflicts.addAll(safSync.conflicts)
                if (safSync.error != null) {
                    safError = safSync.error
                }
            }
        } finally {
            runCatching { session.stagedDir.deleteRecursively() }
        }
        return SafWorkspaceMirror.SyncReport(
            mirrorPath = session.sourceDir.absolutePath,
            createdCount = created,
            updatedCount = updated,
            deletedCount = deleted,
            skippedCount = skipped,
            conflicts = conflicts,
            error = safError,
        )
    }
}
