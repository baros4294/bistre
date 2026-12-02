package dev.bistre.bistre_app

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Log
import java.io.File
import java.util.UUID

/**
 * Copies `content://` URIs into bounded app-cache folders so Dart and Rust receive ordinary
 * POSIX paths, and commits staged export files back into SAF `content://` destinations.
 */
object SharedFiles {
    /** Most files one paste or drop takes. */
    private const val MAX_FILES = 16

    /** Largest file copied from paste or drop, in bytes (core refuses larger attachments). */
    private const val MAX_FILE_BYTES = 50L * 1024 * 1024

    /** Largest file picked via SAF document picker (covers database backups and chat zips). */
    const val MAX_SAF_FILE_BYTES = 128L * 1024 * 1024

    /** Cache subdirectories managed for SAF transfers. */
    const val SAF_PICKED_DIR = "saf_picked"
    const val SAF_EXPORTS_DIR = "saf_exports"

    /** The files on the clipboard, copied into the cache; empty for text only. */
    fun clipboardFiles(context: Context): List<String> {
        val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        val clip = clipboard?.primaryClip ?: return emptyList()
        return copyClip(context, clip)
    }

    /** Copies the URIs of [clip] into a new cache folder and returns their paths. */
    fun copyClip(context: Context, clip: ClipData?): List<String> {
        if (clip == null) return emptyList()
        val uris = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }.take(MAX_FILES)
        if (uris.isEmpty()) return emptyList()
        val dir = File(context.cacheDir, "shared-${System.nanoTime()}")
        if (!dir.mkdirs()) return emptyList()
        return uris.mapIndexedNotNull { index, uri ->
            copyOne(context, uri, dir, "file-$index", MAX_FILE_BYTES)
        }
    }

    /** Copies one SAF [uri] into `cacheDir/[subDir]/<uuid>/<sanitizedName>` up to [maxBytes]. */
    fun copyUriToNamedCacheFile(
        context: Context,
        uri: Uri,
        subDir: String,
        fallbackName: String = "picked-file",
        maxBytes: Long = MAX_SAF_FILE_BYTES,
    ): String? {
        val dir = File(File(context.cacheDir, subDir), UUID.randomUUID().toString())
        if (!dir.mkdirs()) return null
        val path = copyOne(context, uri, dir, fallbackName, maxBytes)
        if (path == null) dir.deleteRecursively()
        return path
    }

    /** Allocates a unique local staging path for a SAF `ACTION_CREATE_DOCUMENT` export. */
    fun stageExportFile(context: Context, defaultName: String): File? {
        val dir = File(File(context.cacheDir, SAF_EXPORTS_DIR), UUID.randomUUID().toString())
        if (!dir.mkdirs()) return null
        return File(dir, sanitizeFileName(defaultName, "bistre-export.bin"))
    }

    /**
     * Streams a staged local export file into the SAF [targetUri] and deletes the staging folder.
     * Returns true only if the stream flushed and closed cleanly.
     */
    fun commitExportFile(context: Context, staged: File, targetUri: Uri): Boolean {
        val parent = staged.parentFile
        return try {
            if (!staged.isFile) return false
            val outStream = context.contentResolver.openOutputStream(targetUri, "wt")
                ?: return false
            outStream.use { output ->
                staged.inputStream().use { input ->
                    val buf = ByteArray(64 * 1024)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        output.write(buf, 0, n)
                    }
                }
                output.flush()
            }
            true
        } catch (err: Throwable) {
            Log.w("Bistre", "SAF export commit failed: ${err.message}")
            false
        } finally {
            runCatching { staged.delete() }
            if (parent != null && parent.parentFile?.name == SAF_EXPORTS_DIR) {
                runCatching { parent.deleteRecursively() }
            }
        }
    }

    /** Removes a staged export file and its parent UUID folder. */
    fun cleanupExportFile(staged: File) {
        val parent = staged.parentFile
        runCatching { staged.delete() }
        if (parent != null && parent.parentFile?.name == SAF_EXPORTS_DIR) {
            runCatching { parent.deleteRecursively() }
        }
    }

    /** Deletes temporary SAF transfer folders older than [maxAgeMs]. */
    fun pruneStaleCacheDir(rootDir: File, maxAgeMs: Long = 24L * 60 * 60 * 1000) {
        if (!rootDir.isDirectory) return
        val cutoff = System.currentTimeMillis() - maxAgeMs
        rootDir.listFiles()?.forEach { child ->
            if (child.lastModified() < cutoff) {
                runCatching { child.deleteRecursively() }
            }
        }
    }

    private fun copyOne(
        context: Context,
        uri: Uri,
        dir: File,
        fallbackName: String,
        maxBytes: Long,
    ): String? {
        val resolver = context.contentResolver
        val name = runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) c.getString(0) else null
            }
        }.getOrNull()
        val safe = sanitizeFileName(name, fallbackName)
        val dest = File(dir, safe)
        return runCatching {
            resolver.openInputStream(uri)?.use { input ->
                dest.outputStream().use { output ->
                    val buf = ByteArray(64 * 1024)
                    var total = 0L
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > maxBytes) throw IllegalStateException("file too large")
                        output.write(buf, 0, n)
                    }
                }
            } ?: return null
            dest.absolutePath
        }.onFailure {
            Log.w("Bistre", "shared file not copied: ${it.message}")
            dest.delete()
        }.getOrNull()
    }

    private fun sanitizeFileName(raw: String?, fallback: String): String {
        val leaf = (raw ?: fallback)
            .substringAfterLast('/')
            .substringAfterLast('\\')
            .replace(Regex("[\\x00-\\x1F]"), "_")
            .trim()
            .trimEnd('.')
        return if (leaf.isEmpty() || leaf == "." || leaf == "..") fallback else leaf
    }
}
