package dev.bistre.bistre_app

import android.app.Activity
import android.content.Intent
import android.net.Uri
import android.os.Bundle
import android.provider.DocumentsContract
import android.util.Log
import android.view.DragEvent
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import java.util.UUID
import java.util.concurrent.ConcurrentHashMap

/**
 * Owns Android SAF document/tree pickers, staged export URIs, `HostHandoff` queue persistence
 * across activity recreation, incoming share intents, and drag-and-drop file ingestion.
 */
internal class AndroidFilePickerHost(
    private val activity: Activity,
    private val lifecycleCoordinator: AndroidLifecycleCoordinator,
    private val launchForResult: (Intent, Int) -> Unit,
) {
    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingPickFileResult: MethodChannel.Result? = null
    private var pendingSaveFileResult: MethodChannel.Result? = null
    private var pendingSaveDefaultName: String = DEFAULT_EXPORT_NAME
    private val pendingExportUrisLazy = lazy(LazyThreadSafetyMode.SYNCHRONIZED) {
        ConcurrentHashMap<String, Uri>()
    }
    private val handoffLock = Any()
    private var pendingHandoffs: ArrayDeque<HostHandoff>? = null

    fun launchPickFolder(result: MethodChannel.Result) {
        pendingFolderResult?.success(null)
        pendingFolderResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
            addFlags(
                Intent.FLAG_GRANT_READ_URI_PERMISSION or
                    Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                    Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
            )
        }
        runCatching { launchForResult(intent, MainActivity.REQ_PICK_FOLDER) }
            .onFailure {
                pendingFolderResult = null
                result.success(null)
            }
    }

    fun launchPickFile(filterSpec: String, result: MethodChannel.Result) {
        pendingPickFileResult?.success(null)
        pendingPickFileResult = result
        val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = resolvePickMimeType(filterSpec)
        }
        runCatching { launchForResult(intent, MainActivity.REQ_PICK_FILE) }
            .onFailure {
                pendingPickFileResult = null
                result.success(null)
            }
    }

    fun launchSaveFile(defaultName: String, filterSpec: String, result: MethodChannel.Result) {
        pendingSaveFileResult?.success(null)
        pendingSaveFileResult = result
        pendingSaveDefaultName = defaultName
        val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
            addCategory(Intent.CATEGORY_OPENABLE)
            type = resolveSaveMimeType(defaultName, filterSpec)
            putExtra(Intent.EXTRA_TITLE, defaultName)
        }
        runCatching { launchForResult(intent, MainActivity.REQ_SAVE_FILE) }
            .onFailure {
                pendingSaveFileResult = null
                result.success(null)
            }
    }

    fun commitSavedFile(path: String, result: MethodChannel.Result) {
        val targetUri = if (pendingExportUrisLazy.isInitialized()) {
            pendingExportUrisLazy.value.remove(path)
        } else {
            null
        }
        if (path.isEmpty() || targetUri == null) {
            result.success(false)
            return
        }
        val appContext = activity.applicationContext
        lifecycleCoordinator.executeIo {
            val ok = SharedFiles.commitExportFile(appContext, File(path), targetUri)
            lifecycleCoordinator.postSuccess(result, ok)
        }
    }

    fun discardSavedFile(path: String, result: MethodChannel.Result) {
        val targetUri = if (pendingExportUrisLazy.isInitialized()) {
            pendingExportUrisLazy.value.remove(path)
        } else {
            null
        }
        lifecycleCoordinator.executeIo {
            if (path.isNotEmpty()) SharedFiles.cleanupExportFile(File(path))
            if (targetUri != null) {
                runCatching { DocumentsContract.deleteDocument(activity.contentResolver, targetUri) }
            }
            lifecycleCoordinator.postSuccess(result, true)
        }
    }

    fun handlePickFolderResult(resultCode: Int, data: Intent?) {
        val cb = pendingFolderResult
        pendingFolderResult = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            lifecycleCoordinator.deliverSuccess(cb, null)
            return
        }
        val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
            Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        runCatching { activity.contentResolver.takePersistableUriPermission(uri, flags) }
            .onFailure { Log.w("Bistre", "takePersistableUriPermission failed: ${it.message}") }
        val appContext = activity.applicationContext
        lifecycleCoordinator.executeIo {
            val mirroredPath = runCatching {
                SafWorkspaceMirror.importTree(appContext, uri).mirrorPath
            }.onFailure { err ->
                Log.w(
                    "Bistre",
                    "SAF workspace import failed: ${err.javaClass.simpleName}: ${err.message}. " +
                        "Re-select the folder with read/write access and retry.",
                )
            }.getOrNull()
            lifecycleCoordinator.postMain {
                deliverPickerResult(cb, AndroidHostContract.PICKER_KIND_FOLDER, mirroredPath)
            }
        }
    }

    fun handlePickFileResult(resultCode: Int, data: Intent?) {
        val cb = pendingPickFileResult
        pendingPickFileResult = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            lifecycleCoordinator.deliverSuccess(cb, null)
            return
        }
        val appContext = activity.applicationContext
        lifecycleCoordinator.executeIo {
            val path = SharedFiles.copyUriToNamedCacheFile(
                appContext,
                uri,
                SharedFiles.SAF_PICKED_DIR,
            )
            lifecycleCoordinator.postMain {
                deliverPickerResult(cb, AndroidHostContract.PICKER_KIND_FILE, path)
            }
        }
    }

    fun handleSaveFileResult(resultCode: Int, data: Intent?) {
        val cb = pendingSaveFileResult
        val defaultName = pendingSaveDefaultName
        pendingSaveFileResult = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            lifecycleCoordinator.deliverSuccess(cb, null)
            return
        }
        val staged = SharedFiles.stageExportFile(activity.applicationContext, defaultName)
        if (staged == null) {
            runCatching { DocumentsContract.deleteDocument(activity.contentResolver, uri) }
            deliverPickerResult(cb, AndroidHostContract.PICKER_KIND_SAVE, null)
        } else {
            pendingExportUrisLazy.value[staged.absolutePath] = uri
            deliverPickerResult(cb, AndroidHostContract.PICKER_KIND_SAVE, staged.absolutePath)
        }
    }

    fun deliverPickerResult(cb: MethodChannel.Result?, kind: String, path: String?) {
        if (lifecycleCoordinator.isDestroyed) return
        if (cb != null) {
            lifecycleCoordinator.deliverSuccess(cb, path)
            return
        }
        if (path != null) {
            val handoff = HostHandoff(
                id = UUID.randomUUID().toString(),
                kind = AndroidHostContract.HANDOFF_KIND_PICKER_RESULT,
                payload = mapOf(
                    AndroidHostContract.PICKER_KEY_KIND to kind,
                    AndroidHostContract.PICKER_KEY_PATH to path,
                ),
            )
            enqueuePendingHandoff(handoff)
            pushPendingHandoff(handoff)
        }
    }

    fun handleIncomingShareIntent(incoming: Intent?): Boolean {
        if (incoming == null || incoming.action != Intent.ACTION_SEND) return false
        val mime = incoming.type?.lowercase(Locale.ROOT).orEmpty()
        if (!mime.startsWith("text/")) return false
        val shared = incoming.getStringExtra(Intent.EXTRA_TEXT)
            ?.trim()
            ?.take(MAX_SHARED_TEXT_CHARS)
            ?.ifEmpty { null }
            ?: return false
        val handoff = HostHandoff(
            id = UUID.randomUUID().toString(),
            kind = AndroidHostContract.HANDOFF_KIND_SHARED_TEXT,
            payload = mapOf(AndroidHostContract.HANDOFF_PAYLOAD_KEY_TEXT to shared),
        )
        enqueuePendingHandoff(handoff)
        pushPendingHandoff(handoff)
        return true
    }

    fun handleIncomingOpenThreadIntent(incoming: Intent?): Boolean {
        val threadId = incoming
            ?.getStringExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID)
            ?.trim()
            ?.ifEmpty { null }
            ?: return false
        incoming.removeExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID)
        val handoff = HostHandoff(
            id = UUID.randomUUID().toString(),
            kind = AndroidHostContract.HANDOFF_KIND_OPEN_THREAD,
            payload = mapOf(AndroidHostContract.HANDOFF_PAYLOAD_KEY_THREAD_ID to threadId),
        )
        enqueuePendingHandoff(handoff)
        pushPendingHandoff(handoff)
        return true
    }

    fun consumePendingHandoffs(): List<Map<String, Any>> {
        val drained = synchronized(handoffLock) {
            val queue = pendingHandoffs
            if (queue == null || queue.isEmpty()) {
                emptyList()
            } else {
                val copy = queue.toList()
                queue.clear()
                copy
            }
        }
        return drained.map { it.toMap() }
    }

    fun consumePendingSharedText(): String? {
        synchronized(handoffLock) {
            val queue = pendingHandoffs ?: return null
            val idx = queue.indexOfFirst {
                it.kind == AndroidHostContract.HANDOFF_KIND_SHARED_TEXT
            }
            if (idx < 0) return null
            val removed = queue.removeAt(idx)
            return removed.payload[AndroidHostContract.HANDOFF_PAYLOAD_KEY_TEXT]
        }
    }

    fun saveInstanceState(outState: Bundle) {
        outState.putString(STATE_SAVE_DEFAULT_NAME, pendingSaveDefaultName)
        val serializedHandoffs = synchronized(handoffLock) {
            val queue = pendingHandoffs
            ArrayList<String>(queue?.size ?: 0).apply {
                if (queue != null) {
                    for (handoff in queue) {
                        add(handoff.toJsonString())
                    }
                }
            }
        }
        outState.putStringArrayList(STATE_PENDING_HANDOFFS, serializedHandoffs)
        val exportMap = if (pendingExportUrisLazy.isInitialized()) pendingExportUrisLazy.value else null
        val keys = ArrayList<String>(exportMap?.size ?: 0)
        val uris = ArrayList<String>(exportMap?.size ?: 0)
        if (exportMap != null) {
            for ((k, v) in exportMap) {
                keys.add(k)
                uris.add(v.toString())
            }
        }
        outState.putStringArrayList(STATE_EXPORT_KEYS, keys)
        outState.putStringArrayList(STATE_EXPORT_URIS, uris)
    }

    fun restorePendingState(savedInstanceState: Bundle?) {
        if (savedInstanceState == null) return
        pendingSaveDefaultName = savedInstanceState.getString(STATE_SAVE_DEFAULT_NAME)
            ?.ifBlank { DEFAULT_EXPORT_NAME } ?: DEFAULT_EXPORT_NAME
        val savedHandoffs = savedInstanceState.getStringArrayList(STATE_PENDING_HANDOFFS)
        if (savedHandoffs != null) {
            synchronized(handoffLock) {
                pendingHandoffs?.clear()
                for (raw in savedHandoffs) {
                    val parsed = HostHandoff.fromJsonString(raw) ?: continue
                    enqueuePendingHandoffLocked(parsed)
                }
            }
        } else {
            val legacyShared = savedInstanceState.getString(STATE_SHARED_TEXT)?.trim()?.ifEmpty { null }
            if (legacyShared != null) {
                enqueuePendingHandoff(
                    HostHandoff(
                        id = UUID.randomUUID().toString(),
                        kind = AndroidHostContract.HANDOFF_KIND_SHARED_TEXT,
                        payload = mapOf(AndroidHostContract.HANDOFF_PAYLOAD_KEY_TEXT to legacyShared),
                    ),
                )
            }
        }
        val keys = savedInstanceState.getStringArrayList(STATE_EXPORT_KEYS)
        val uris = savedInstanceState.getStringArrayList(STATE_EXPORT_URIS)
        if (keys != null && uris != null) {
            val n = minOf(keys.size, uris.size)
            for (i in 0 until n) {
                runCatching { Uri.parse(uris[i]) }.getOrNull()?.let { uri ->
                    pendingExportUrisLazy.value[keys[i]] = uri
                }
            }
        }
    }

    fun listenForDrops() {
        activity.window?.decorView?.setOnDragListener { _, event ->
            when (event.action) {
                DragEvent.ACTION_DRAG_STARTED -> {
                    val desc = event.clipDescription ?: return@setOnDragListener false
                    (0 until desc.mimeTypeCount).any { desc.getMimeType(it) != "text/plain" }
                }
                DragEvent.ACTION_DROP -> {
                    val permissions = activity.requestDragAndDropPermissions(event)
                    val clip = event.clipData
                    val appContext = activity.applicationContext
                    lifecycleCoordinator.executeIo(onRejected = { permissions?.release() }) {
                        val files = SharedFiles.copyClip(appContext, clip)
                        permissions?.release()
                        if (files.isNotEmpty()) {
                            lifecycleCoordinator.invokeChannelMethod(
                                AndroidHostContract.DESKTOP_HOST_CHANNEL,
                                AndroidHostContract.CALLBACK_FILES_DROPPED,
                                files,
                            )
                        }
                    }
                    true
                }
                else -> true
            }
        }
    }

    fun destroy() {
        runCatching { activity.window?.decorView?.setOnDragListener(null) }
        lifecycleCoordinator.deliverSuccess(pendingFolderResult, null)
        pendingFolderResult = null
        lifecycleCoordinator.deliverError(pendingPickFileResult, "ACTIVITY_DESTROYED", "Activity destroyed")
        pendingPickFileResult = null
        lifecycleCoordinator.deliverError(pendingSaveFileResult, "ACTIVITY_DESTROYED", "Activity destroyed")
        pendingSaveFileResult = null
        if (pendingExportUrisLazy.isInitialized()) {
            pendingExportUrisLazy.value.clear()
        }
        synchronized(handoffLock) {
            pendingHandoffs?.clear()
            pendingHandoffs = null
        }
    }

    private fun enqueuePendingHandoffLocked(handoff: HostHandoff) {
        val queue = pendingHandoffs ?: ArrayDeque<HostHandoff>().also { pendingHandoffs = it }
        while (queue.size >= AndroidHostContract.MAX_PENDING_HANDOFFS) {
            queue.removeFirst()
        }
        queue.addLast(handoff)
    }

    private fun enqueuePendingHandoff(handoff: HostHandoff) {
        synchronized(handoffLock) {
            enqueuePendingHandoffLocked(handoff)
        }
    }

    private fun removePendingHandoff(handoffId: String) {
        synchronized(handoffLock) {
            pendingHandoffs?.removeAll { it.id == handoffId }
        }
    }

    private fun pushPendingHandoff(handoff: HostHandoff) {
        if (lifecycleCoordinator.channel(AndroidHostContract.DESKTOP_HOST_CHANNEL) == null ||
            lifecycleCoordinator.isDestroyed
        ) {
            return
        }
        val ack = object : MethodChannel.Result {
            override fun success(result: Any?) {
                removePendingHandoff(handoff.id)
            }
            override fun error(code: String, message: String?, details: Any?) {}
            override fun notImplemented() {}
        }
        lifecycleCoordinator.postMain {
            val ch = lifecycleCoordinator.channel(AndroidHostContract.DESKTOP_HOST_CHANNEL)
                ?: return@postMain
            when (handoff.kind) {
                AndroidHostContract.HANDOFF_KIND_SHARED_TEXT -> {
                    val text = handoff.payload[AndroidHostContract.HANDOFF_PAYLOAD_KEY_TEXT]
                        ?: return@postMain
                    ch.invokeMethod(AndroidHostContract.CALLBACK_SHARED_TEXT, text, ack)
                }
                AndroidHostContract.HANDOFF_KIND_PICKER_RESULT -> {
                    val kind = handoff.payload[AndroidHostContract.PICKER_KEY_KIND] ?: return@postMain
                    val path = handoff.payload[AndroidHostContract.PICKER_KEY_PATH] ?: return@postMain
                    ch.invokeMethod(
                        AndroidHostContract.CALLBACK_PENDING_PICKER_RESULT,
                        mapOf(
                            AndroidHostContract.PICKER_KEY_KIND to kind,
                            AndroidHostContract.PICKER_KEY_PATH to path,
                            AndroidHostContract.HANDOFF_KEY_ID to handoff.id,
                        ),
                        ack,
                    )
                }
                AndroidHostContract.HANDOFF_KIND_OPEN_THREAD -> {
                    val threadId = handoff.payload[AndroidHostContract.HANDOFF_PAYLOAD_KEY_THREAD_ID]
                        ?: return@postMain
                    ch.invokeMethod(
                        AndroidHostContract.CALLBACK_OPEN_THREAD,
                        mapOf(
                            AndroidHostContract.HANDOFF_KEY_ID to handoff.id,
                            AndroidHostContract.HANDOFF_PAYLOAD_KEY_THREAD_ID to threadId,
                        ),
                        ack,
                    )
                }
            }
        }
    }

    companion object {
        const val DEFAULT_EXPORT_NAME = "bistre-export.bin"
        private const val MAX_SHARED_TEXT_CHARS = 128 * 1024
        private const val STATE_SAVE_DEFAULT_NAME = "bistre.pendingSaveDefaultName"
        private const val STATE_SHARED_TEXT = "bistre.pendingSharedText"
        private const val STATE_PENDING_HANDOFFS = "bistre.pendingHandoffs"
        private const val STATE_EXPORT_KEYS = "bistre.pendingExportKeys"
        private const val STATE_EXPORT_URIS = "bistre.pendingExportUris"
        private val IMAGE_ONLY_EXTS = setOf("png", "jpg", "jpeg", "webp", "gif", "bmp", "svg")

        internal fun resolvePickMimeType(filterSpec: String): String {
            val exts = filterSpec
                .split(';', ',', ' ')
                .map { it.trim().lowercase(Locale.ROOT).removePrefix("*.") }
                .filter { it.isNotEmpty() && it != "*" }
            return if (exts.isNotEmpty() && exts.all { it in IMAGE_ONLY_EXTS }) {
                "image/*"
            } else {
                "*/*"
            }
        }

        internal fun resolveSaveMimeType(defaultName: String, filterSpec: String): String {
            val ext = defaultName.substringAfterLast('.', "").lowercase(Locale.ROOT).ifEmpty {
                filterSpec
                    .split(';', ',', ' ')
                    .map { it.trim().lowercase(Locale.ROOT).removePrefix("*.") }
                    .firstOrNull { it.isNotEmpty() && it != "*" }
                    .orEmpty()
            }
            return when (ext) {
                "json" -> "application/json"
                "md", "markdown" -> "text/markdown"
                "txt" -> "text/plain"
                "zip" -> "application/zip"
                "png" -> "image/png"
                "jpg", "jpeg" -> "image/jpeg"
                "webp" -> "image/webp"
                "sqlite3", "db" -> "application/x-sqlite3"
                else -> "application/octet-stream"
            }
        }
    }
}
