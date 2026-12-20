package dev.bistre.bistre_app

import android.content.ClipData
import android.content.ClipboardManager
import android.content.Context
import android.net.Uri
import android.provider.OpenableColumns
import android.util.Log
import android.webkit.MimeTypeMap
import java.io.File
import java.io.InputStream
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

    /**
     * Cache subdirectories managed for SAF transfers and pasted/dropped files (`A-106`).
     * Only `shared_exports/` is exposed by `res/xml/shared_paths.xml`; `saf_exports/` (which
     * temporarily stages database backups and chat zips before SAF commit) stays strictly private.
     */
    const val SHARED_EXPORTS_DIR = "shared_exports"
    const val SAF_PICKED_DIR = "shared_exports/saf_picked"
    const val SAF_EXPORTS_DIR = "saf_exports"
    const val SHARED_PASTE_DIR = "shared_exports/shared_paste"

    /** Reads the clipboard's primary clip on the main thread; null when empty or unavailable. */
    fun readPrimaryClip(context: Context): ClipData? {
        val clipboard = context.getSystemService(Context.CLIPBOARD_SERVICE) as? ClipboardManager
        return runCatching { clipboard?.primaryClip }.getOrNull()
    }

    /** Copies the URIs of [clip] into a new cache folder and returns their paths. */
    fun copyClip(context: Context, clip: ClipData?): List<String> {
        if (clip == null) return emptyList()
        val uris = (0 until clip.itemCount).mapNotNull { clip.getItemAt(it).uri }.take(MAX_FILES)
        if (uris.isEmpty()) return emptyList()
        val mimeHint = firstNonTextMime(clip)
        val dir = File(File(context.cacheDir, SHARED_PASTE_DIR), UUID.randomUUID().toString())
        if (!dir.mkdirs()) return emptyList()
        val copied = uris.mapIndexedNotNull { index, uri ->
            copyOne(context, uri, dir, "file-$index", MAX_FILE_BYTES, mimeHint)
        }
        if (copied.isEmpty()) runCatching { dir.deleteRecursively() }
        return copied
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
        mimeHint: String? = null,
    ): String? {
        val resolver = context.contentResolver
        val name = runCatching {
            resolver.query(uri, arrayOf(OpenableColumns.DISPLAY_NAME), null, null, null)?.use { c ->
                if (c.moveToFirst()) c.getString(0) else null
            }
        }.getOrNull()
        val resolvedMime = runCatching { resolver.getType(uri) }.getOrNull() ?: mimeHint
        val safeBase = sanitizeFileName(name, fallbackName)
        var dest: File? = null
        return runCatching {
            openUriStream(resolver, uri, resolvedMime)?.use { input ->
                val buf = ByteArray(64 * 1024)
                val firstRead = input.read(buf)
                if (firstRead <= 0) return null
                val finalName = ensureExtension(safeBase, resolvedMime, buf, firstRead)
                val outFile = File(dir, finalName)
                dest = outFile
                outFile.outputStream().use { output ->
                    var total = firstRead.toLong()
                    if (total > maxBytes) throw IllegalStateException("file too large")
                    output.write(buf, 0, firstRead)
                    while (true) {
                        val n = input.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > maxBytes) throw IllegalStateException("file too large")
                        output.write(buf, 0, n)
                    }
                }
                outFile.absolutePath
            }
        }.onFailure {
            Log.w("Bistre", "shared file not copied: ${it.message}")
            dest?.delete()
        }.getOrNull()
    }

    private fun openUriStream(
        resolver: android.content.ContentResolver,
        uri: Uri,
        preferredMime: String?,
    ): InputStream? {
        val direct = runCatching { resolver.openInputStream(uri) }.getOrNull()
        if (direct != null) return direct
        val mime = preferredMime?.takeIf { it.contains('/') } ?: "image/*"
        val afd = runCatching {
            resolver.openTypedAssetFileDescriptor(uri, mime, null)
        }.getOrNull() ?: return null
        return runCatching { afd.createInputStream() }.onFailure {
            runCatching { afd.close() }
        }.getOrNull()
    }

    private fun firstNonTextMime(clip: ClipData): String? {
        val desc = clip.description ?: return null
        for (i in 0 until desc.mimeTypeCount) {
            val mime = desc.getMimeType(i)?.trim()?.lowercase() ?: continue
            if (mime.startsWith("image/")) return mime
        }
        for (i in 0 until desc.mimeTypeCount) {
            val mime = desc.getMimeType(i)?.trim()?.lowercase() ?: continue
            if (!mime.startsWith("text/")) return mime
        }
        return null
    }

    private fun ensureExtension(
        fileName: String,
        mimeType: String?,
        head: ByteArray,
        headLen: Int,
    ): String {
        val dot = fileName.lastIndexOf('.')
        if (dot > 0 && dot < fileName.length - 1) return fileName
        val ext = extensionForMime(mimeType) ?: sniffImageExtension(head, headLen)
        return if (ext != null) "$fileName.$ext" else fileName
    }

    private fun extensionForMime(mimeType: String?): String? {
        val clean = mimeType?.trim()?.lowercase()?.substringBefore(';') ?: return null
        if (clean.isEmpty() || clean.endsWith("/*")) return null
        return when (clean) {
            "image/png" -> "png"
            "image/jpeg", "image/jpg" -> "jpg"
            "image/webp" -> "webp"
            "image/gif" -> "gif"
            "application/pdf" -> "pdf"
            else -> MimeTypeMap.getSingleton().getExtensionFromMimeType(clean)?.takeIf {
                it.isNotEmpty() && it.all { ch -> ch.isLetterOrDigit() }
            }
        }
    }

    private fun sniffImageExtension(buf: ByteArray, len: Int): String? {
        if (len >= 8 &&
            buf[0] == 0x89.toByte() &&
            buf[1] == 0x50.toByte() &&
            buf[2] == 0x4E.toByte() &&
            buf[3] == 0x47.toByte() &&
            buf[4] == 0x0D.toByte() &&
            buf[5] == 0x0A.toByte() &&
            buf[6] == 0x1A.toByte() &&
            buf[7] == 0x0A.toByte()
        ) {
            return "png"
        }
        if (len >= 6 &&
            buf[0] == 0x47.toByte() &&
            buf[1] == 0x49.toByte() &&
            buf[2] == 0x46.toByte() &&
            buf[3] == 0x38.toByte() &&
            (buf[4] == 0x37.toByte() || buf[4] == 0x39.toByte()) &&
            buf[5] == 0x61.toByte()
        ) {
            return "gif"
        }
        if (len >= 3 &&
            buf[0] == 0xFF.toByte() &&
            buf[1] == 0xD8.toByte() &&
            buf[2] == 0xFF.toByte()
        ) {
            return "jpg"
        }
        if (len >= 12 &&
            buf[0] == 0x52.toByte() &&
            buf[1] == 0x49.toByte() &&
            buf[2] == 0x46.toByte() &&
            buf[3] == 0x46.toByte() &&
            buf[8] == 0x57.toByte() &&
            buf[9] == 0x45.toByte() &&
            buf[10] == 0x42.toByte() &&
            buf[11] == 0x50.toByte()
        ) {
            return "webp"
        }
        return null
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
