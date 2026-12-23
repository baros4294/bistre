package dev.bistre.bistre_app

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
    const val CALLBACK_SHARED_TEXT = "onSharedText"
    const val CALLBACK_WORKSPACE_SYNC_RESULT = "onWorkspaceSyncResult"
    const val CALLBACK_PENDING_PICKER_RESULT = "onPendingPickerResult"
    const val CALLBACK_FILES_DROPPED = "onFilesDropped"
    const val CALLBACK_MIC_PCM_CHUNK = "onMicPcmChunk"
    const val CALLBACK_MEDIA_PLAYBACK_FAILED = "onMediaPlaybackFailed"

    val DESKTOP_HOST_CALLBACKS: Set<String> = setOf(
        CALLBACK_SHARED_TEXT,
        CALLBACK_WORKSPACE_SYNC_RESULT,
        CALLBACK_PENDING_PICKER_RESULT,
        CALLBACK_FILES_DROPPED,
        CALLBACK_MIC_PCM_CHUNK,
        CALLBACK_MEDIA_PLAYBACK_FAILED,
    )

    // Dart-to-Host cold-start replay method on `bistre/desktop_host`.
    const val METHOD_CONSUME_PENDING_SHARED_TEXT = "consumePendingSharedText"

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
