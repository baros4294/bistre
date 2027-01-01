package dev.bistre.bistre_app

import org.json.JSONObject

/**
 * Shared typed channel contract for Android `bistre/desktop_host` and `dev.bistre.app/power_guard`.
 *
 * Mirrored in Dart by `apps/bistre_app/lib/platform/android_host_contract.dart` and verified by
 * automated Dart and Kotlin (Robolectric) contract tests.
 */
object AndroidHostContract {
    const val DESKTOP_HOST_CHANNEL = "bistre/desktop_host"
    const val POWER_GUARD_CHANNEL = "dev.bistre.app/power_guard"

    // Host-to-Dart callbacks emitted on `bistre/desktop_host`.
    const val CALLBACK_FLUTTER_UI_DISPLAYED = "onFlutterUiDisplayed"
    const val CALLBACK_SHARED_TEXT = "onSharedText"
    const val CALLBACK_OPEN_THREAD = "onOpenThread"
    const val CALLBACK_WORKSPACE_SYNC_RESULT = "onWorkspaceSyncResult"
    const val CALLBACK_PENDING_PICKER_RESULT = "onPendingPickerResult"
    const val CALLBACK_FILES_DROPPED = "onFilesDropped"
    const val CALLBACK_MIC_PCM_CHUNK = "onMicPcmChunk"
    const val CALLBACK_DICTATION_PARTIAL = "onDictationPartial"
    const val CALLBACK_MEDIA_PLAYBACK_FAILED = "onMediaPlaybackFailed"
    const val CALLBACK_MEDIA_PLAYBACK_PROGRESS = "onMediaPlaybackProgress"
    const val CALLBACK_MEDIA_PLAYBACK_COMPLETED = "onMediaPlaybackCompleted"

    val DESKTOP_HOST_CALLBACKS: Set<String> = setOf(
        CALLBACK_FLUTTER_UI_DISPLAYED,
        CALLBACK_SHARED_TEXT,
        CALLBACK_OPEN_THREAD,
        CALLBACK_WORKSPACE_SYNC_RESULT,
        CALLBACK_PENDING_PICKER_RESULT,
        CALLBACK_FILES_DROPPED,
        CALLBACK_MIC_PCM_CHUNK,
        CALLBACK_DICTATION_PARTIAL,
        CALLBACK_MEDIA_PLAYBACK_FAILED,
        CALLBACK_MEDIA_PLAYBACK_PROGRESS,
        CALLBACK_MEDIA_PLAYBACK_COMPLETED,
    )

    // Dart-to-Host cold-start replay, display gate, notification audio, and idle compaction methods on `bistre/desktop_host`.
    const val METHOD_CONSUME_PENDING_SHARED_TEXT = "consumePendingSharedText"
    const val METHOD_CONSUME_PENDING_HANDOFFS = "consumePendingHandoffs"
    const val METHOD_WAIT_FOR_FIRST_FRAME_DISPLAYED = "waitForFirstFrameDisplayed"
    const val METHOD_WAIT_FOR_DEFERRED_MAINTENANCE = "waitForDeferredMaintenance"
    const val METHOD_TRIM_HOST_MEMORY = "trimHostMemory"
    const val METHOD_PLAY_NOTIFICATION_SOUND = "playNotificationSound"
    const val ARG_NOTIFICATION_SOUND_BYTES = "bytes"
    const val ARG_RESPECT_SYSTEM_QUIET = "respectSystemQuiet"

    // `onFlutterUiDisplayed` direct bootstrap prewarm payload keys.
    const val BOOTSTRAP_KEY_DATA_DIR = "dataDir"
    const val BOOTSTRAP_KEY_VAULT_KEY = "vaultKey"
    const val BOOTSTRAP_KEY_VAULT_ERROR_CODE = "vaultErrorCode"
    const val BOOTSTRAP_KEY_VAULT_ERROR_PERMANENT = "vaultErrorPermanent"
    const val BOOTSTRAP_KEY_VAULT_ERROR_MESSAGE = "vaultErrorMessage"

    val BOOTSTRAP_PAYLOAD_KEYS: Set<String> = setOf(
        BOOTSTRAP_KEY_DATA_DIR,
        BOOTSTRAP_KEY_VAULT_KEY,
        BOOTSTRAP_KEY_VAULT_ERROR_CODE,
        BOOTSTRAP_KEY_VAULT_ERROR_PERMANENT,
        BOOTSTRAP_KEY_VAULT_ERROR_MESSAGE,
    )

    // Typed `HostHandoff` envelope keys, kinds, and payload keys.
    const val HANDOFF_KEY_ID = "id"
    const val HANDOFF_KEY_KIND = "kind"
    const val HANDOFF_KEY_PAYLOAD = "payload"
    const val HANDOFF_KIND_SHARED_TEXT = "sharedText"
    const val HANDOFF_KIND_PICKER_RESULT = "pickerResult"
    const val HANDOFF_KIND_OPEN_THREAD = "openThread"
    const val HANDOFF_PAYLOAD_KEY_TEXT = "text"
    const val HANDOFF_PAYLOAD_KEY_THREAD_ID = "threadId"
    const val EXTRA_OPEN_THREAD_ID = "dev.bistre.bistre_app.EXTRA_OPEN_THREAD_ID"
    const val MAX_PENDING_HANDOFFS = 16

    val HANDOFF_KEYS: Set<String> = setOf(
        HANDOFF_KEY_ID,
        HANDOFF_KEY_KIND,
        HANDOFF_KEY_PAYLOAD,
    )

    val HANDOFF_KINDS: Set<String> = setOf(
        HANDOFF_KIND_SHARED_TEXT,
        HANDOFF_KIND_PICKER_RESULT,
        HANDOFF_KIND_OPEN_THREAD,
    )

    // `onPendingPickerResult` payload keys and kinds.
    const val PICKER_KEY_KIND = "kind"
    const val PICKER_KEY_PATH = "path"
    const val PICKER_KIND_FILE = "file"
    const val PICKER_KIND_FOLDER = "folder"
    const val PICKER_KIND_SAVE = "save"

    val PENDING_PICKER_KEYS: Set<String> = setOf(
        PICKER_KEY_KIND,
        PICKER_KEY_PATH,
    )

    // `onWorkspaceSyncResult` report item keys (matching `SafWorkspaceMirror.SyncReport.toMap`).
    const val SYNC_KEY_OK = "ok"
    const val SYNC_KEY_MIRROR_PATH = "mirrorPath"
    const val SYNC_KEY_CREATED = "created"
    const val SYNC_KEY_UPDATED = "updated"
    const val SYNC_KEY_DELETED = "deleted"
    const val SYNC_KEY_SKIPPED = "skipped"
    const val SYNC_KEY_CONFLICTS = "conflicts"
    const val SYNC_KEY_ERROR = "error"
    const val SYNC_CONFLICT_KEY_PATH = "path"
    const val SYNC_CONFLICT_KEY_REASON = "reason"

    val WORKSPACE_SYNC_REPORT_KEYS: Set<String> = setOf(
        SYNC_KEY_OK,
        SYNC_KEY_MIRROR_PATH,
        SYNC_KEY_CREATED,
        SYNC_KEY_UPDATED,
        SYNC_KEY_DELETED,
        SYNC_KEY_SKIPPED,
        SYNC_KEY_CONFLICTS,
        SYNC_KEY_ERROR,
    )

    // `dev.bistre.app/power_guard` methods, callbacks, and `startAgentService` argument keys.
    const val METHOD_START_AGENT_SERVICE = "startAgentService"
    const val CALLBACK_POWER_EVENT = "onPowerEvent"
    const val POWER_EVENT_KEY_EVENT = "event"

    const val ARG_ACTIVE_COUNT = "activeCount"
    const val ARG_SUMMARY = "summary"
    const val ARG_HOLD_LOCKS = "holdLocks"
    const val ARG_KEEP_READY = "keepReady"
    const val ARG_NEEDS_MIC = "needsMic"
    const val ARG_NEEDS_MEDIA_PLAYBACK = "needsMediaPlayback"

    val START_AGENT_SERVICE_ARGS: Set<String> = setOf(
        ARG_ACTIVE_COUNT,
        ARG_SUMMARY,
        ARG_HOLD_LOCKS,
        ARG_KEEP_READY,
        ARG_NEEDS_MIC,
        ARG_NEEDS_MEDIA_PLAYBACK,
    )
}

/** Shared typed native-to-Flutter handoff envelope (`id`, `kind`, `payload`). */
data class HostHandoff(
    val id: String,
    val kind: String,
    val payload: Map<String, String>,
) {
    fun toMap(): Map<String, Any> = mapOf(
        AndroidHostContract.HANDOFF_KEY_ID to id,
        AndroidHostContract.HANDOFF_KEY_KIND to kind,
        AndroidHostContract.HANDOFF_KEY_PAYLOAD to payload,
    )

    fun toJsonString(): String {
        val payloadObj = JSONObject()
        for ((k, v) in payload) {
            payloadObj.put(k, v)
        }
        return JSONObject()
            .put(AndroidHostContract.HANDOFF_KEY_ID, id)
            .put(AndroidHostContract.HANDOFF_KEY_KIND, kind)
            .put(AndroidHostContract.HANDOFF_KEY_PAYLOAD, payloadObj)
            .toString()
    }

    companion object {
        fun fromJsonString(raw: String): HostHandoff? = runCatching {
            val obj = JSONObject(raw)
            val id = obj.optString(AndroidHostContract.HANDOFF_KEY_ID, "").trim()
            val kind = obj.optString(AndroidHostContract.HANDOFF_KEY_KIND, "").trim()
            val payloadObj = obj.optJSONObject(AndroidHostContract.HANDOFF_KEY_PAYLOAD) ?: return null
            if (id.isEmpty() || kind !in AndroidHostContract.HANDOFF_KINDS) return null
            val payload = LinkedHashMap<String, String>()
            val keys = payloadObj.keys()
            while (keys.hasNext()) {
                val k = keys.next()
                payload[k] = payloadObj.optString(k, "")
            }
            HostHandoff(id = id, kind = kind, payload = payload)
        }.getOrNull()
    }
}
