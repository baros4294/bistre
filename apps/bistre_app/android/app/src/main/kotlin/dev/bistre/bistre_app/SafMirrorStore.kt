package dev.bistre.bistre_app

import android.content.Context
import android.util.AtomicFile
import android.util.Log
import org.json.JSONObject
import java.io.File
import java.io.InputStream
import java.nio.file.Files
import java.nio.file.StandardCopyOption
import java.security.MessageDigest
import java.util.Locale
import java.util.UUID

/**
 * Atomic file transfer, SHA-256 hashing, local tree scanning, and metadata persistence for
 * [SafWorkspaceMirror]. All local writes stage into a sibling temp file and rename atomically
 * so partial copy failures never corrupt previously mirrored files.
 */
internal object SafMirrorStore {
    enum class StreamWriteFailure {
        SIZE_LIMIT_EXCEEDED,
        IO_ERROR,
    }

    sealed interface StreamWriteResult {
        data class Ok(val sha256: String, val bytesWritten: Long) : StreamWriteResult
        data class Failed(val kind: StreamWriteFailure, val message: String) : StreamWriteResult
    }

    fun streamToFileAtomicWithSha256(
        input: InputStream,
        dest: File,
        maxBytes: Long,
    ): StreamWriteResult {
        val parent = dest.parentFile ?: return StreamWriteResult.Failed(
            StreamWriteFailure.IO_ERROR,
            "SAF mirror write failed: Target path has no parent directory. Re-select the workspace folder.",
        )
        parent.mkdirs()
        val tempFile = File(parent, ".bistre_tmp_${UUID.randomUUID()}")
        val digest = MessageDigest.getInstance("SHA-256")
        val buf = ByteArray(32 * 1024)
        var total = 0L
        try {
            input.use { src ->
                tempFile.outputStream().use { out ->
                    while (true) {
                        val n = src.read(buf)
                        if (n < 0) break
                        total += n
                        if (total > maxBytes) {
                            runCatching { tempFile.delete() }
                            return StreamWriteResult.Failed(
                                StreamWriteFailure.SIZE_LIMIT_EXCEEDED,
                                "SAF mirror write skipped: File exceeded limit of $maxBytes bytes. " +
                                    "Exclude large binaries or raise the mirror cap.",
                            )
                        }
                        digest.update(buf, 0, n)
                        out.write(buf, 0, n)
                    }
                    out.flush()
                }
            }
            if (SafPathPolicy.isSymlink(dest)) {
                runCatching { tempFile.delete() }
                return StreamWriteResult.Failed(
                    StreamWriteFailure.IO_ERROR,
                    "SAF mirror write blocked: Destination is a symbolic link. Remove the symlink and retry.",
                )
            }
            try {
                Files.move(
                    tempFile.toPath(),
                    dest.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                    StandardCopyOption.ATOMIC_MOVE,
                )
            } catch (_: Throwable) {
                Files.move(
                    tempFile.toPath(),
                    dest.toPath(),
                    StandardCopyOption.REPLACE_EXISTING,
                )
            }
            return StreamWriteResult.Ok(bytesToHex(digest.digest()), total)
        } catch (err: Throwable) {
            runCatching { tempFile.delete() }
            val msg = "SAF mirror write failed: ${err.javaClass.simpleName}: ${err.message}. " +
                "Verify storage space and folder permissions, then retry."
            Log.w("Bistre", msg)
            return StreamWriteResult.Failed(StreamWriteFailure.IO_ERROR, msg)
        }
    }

    fun copyFileBoundedAtomic(src: File, dst: File, maxBytes: Long): Boolean {
        if (SafPathPolicy.isSymlink(src) || SafPathPolicy.isSymlink(dst)) return false
        return runCatching {
            src.inputStream().use { input ->
                streamToFileAtomicWithSha256(input, dst, maxBytes) is StreamWriteResult.Ok
            }
        }.getOrDefault(false)
    }

    fun scanLocalFiles(
        root: File,
        isForbiddenSecret: (String) -> Boolean,
    ): Map<String, File> {
        val out = linkedMapOf<String, File>()
        if (!root.isDirectory || SafPathPolicy.isSymlink(root)) return out
        var totalBytes = 0L
        fun walk(dir: File, prefix: String, depth: Int) {
            if (depth > SafWorkspaceMirror.MAX_MIRROR_DEPTH ||
                out.size >= SafWorkspaceMirror.MAX_MIRROR_FILES
            ) {
                return
            }
            val children = dir.listFiles()?.sortedBy { it.name } ?: return
            for (child in children) {
                if (out.size >= SafWorkspaceMirror.MAX_MIRROR_FILES) return
                if (child.name.startsWith(".bistre_tmp_")) continue
                if (SafPathPolicy.isSymlink(child)) continue
                if (!SafPathPolicy.isSafeChildName(child.name)) continue
                val rel = if (prefix.isEmpty()) child.name else "$prefix/${child.name}"
                if (child.isDirectory) {
                    if (child.name.lowercase(Locale.ROOT) in SafPathPolicy.SKIPPED_TREE_DIRS) continue
                    if (isForbiddenSecret(rel)) continue
                    walk(child, rel, depth + 1)
                } else if (child.isFile) {
                    if (isForbiddenSecret(rel)) continue
                    val len = child.length()
                    if (len > SafWorkspaceMirror.MAX_MIRROR_SINGLE_FILE_BYTES ||
                        totalBytes + len > SafWorkspaceMirror.MAX_MIRROR_TOTAL_BYTES
                    ) {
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

    fun pruneRemovedMirrorFiles(mirrorRoot: File, keepRelPaths: Set<String>) {
        fun walk(dir: File, prefix: String, depth: Int) {
            if (depth > SafWorkspaceMirror.MAX_MIRROR_DEPTH || SafPathPolicy.isSymlink(dir)) return
            val children = dir.listFiles() ?: return
            for (child in children) {
                val rel = if (prefix.isEmpty()) child.name else "$prefix/${child.name}"
                if (SafPathPolicy.isSymlink(child) || child.name.startsWith(".bistre_tmp_")) {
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

    fun sha256File(file: File): String? {
        if (!file.isFile || SafPathPolicy.isSymlink(file)) return null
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

    fun sha256Hex(bytes: ByteArray): String =
        bytesToHex(MessageDigest.getInstance("SHA-256").digest(bytes))

    fun bytesToHex(bytes: ByteArray): String =
        bytes.joinToString("") { "%02x".format(it) }

    private fun metaDir(context: Context): File =
        File(context.filesDir, SafWorkspaceMirror.MIRROR_META_DIR).apply { mkdirs() }

    fun saveMirrorState(context: Context, state: SafWorkspaceMirror.MirrorState) {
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
            Log.w(
                "Bistre",
                "SAF mirror metadata save failed: ${err.javaClass.simpleName}: ${err.message}. " +
                    "Free storage space and re-sync the workspace.",
            )
        }
    }

    fun loadAllMirrorStates(context: Context): List<SafWorkspaceMirror.MirrorState> {
        val dir = File(context.filesDir, SafWorkspaceMirror.MIRROR_META_DIR)
        if (!dir.isDirectory) return emptyList()
        return dir.listFiles()
            ?.filter { it.isFile && it.name.endsWith(".json") }
            ?.mapNotNull { parseMirrorState(it) }
            .orEmpty()
    }

    fun findMirrorStateByPath(context: Context, mirrorPath: String): SafWorkspaceMirror.MirrorState? {
        val canonical = runCatching { File(mirrorPath).canonicalPath }.getOrDefault(mirrorPath)
        return loadAllMirrorStates(context).firstOrNull { state ->
            val stateCanon = runCatching { File(state.mirrorPath).canonicalPath }
                .getOrDefault(state.mirrorPath)
            state.mirrorPath == mirrorPath || stateCanon == canonical
        }
    }

    private fun parseMirrorState(file: File): SafWorkspaceMirror.MirrorState? = runCatching {
        val json = JSONObject(file.readText(Charsets.UTF_8))
        val filesJson = json.optJSONObject("files") ?: JSONObject()
        val files = mutableMapOf<String, SafWorkspaceMirror.MirrorFileBaseline>()
        val keys = filesJson.keys()
        while (keys.hasNext()) {
            val rel = keys.next()
            val item = filesJson.optJSONObject(rel) ?: continue
            files[rel] = SafWorkspaceMirror.MirrorFileBaseline(
                sha256 = item.optString("sha256", ""),
                lastModifiedMs = item.optLong("lastModifiedMs", 0L),
                sizeBytes = item.optLong("sizeBytes", 0L),
                documentId = item.optString("documentId", "").ifEmpty { null },
            )
        }
        SafWorkspaceMirror.MirrorState(
            mirrorId = json.getString("mirrorId"),
            treeUri = json.getString("treeUri"),
            mirrorPath = json.getString("mirrorPath"),
            files = files,
        )
    }.getOrNull()
}
