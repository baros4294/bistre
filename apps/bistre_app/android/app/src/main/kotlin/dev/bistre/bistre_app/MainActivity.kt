package dev.bistre.bistre_app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.SystemClock
import android.util.Log
import androidx.core.view.WindowCompat
import androidx.profileinstaller.ProfileInstaller
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicInteger

/** Thrown when native Android HTTP/TLS bridge initialization fails (fail-closed). */
class TlsVerifierInitException(
    message: String,
    cause: Throwable? = null,
) : IllegalStateException(message, cause)

class MainActivity : FlutterActivity() {
    internal val lifecycleCoordinator = AndroidLifecycleCoordinator()
    private var filePickerHost: AndroidFilePickerHost? = null
    private var powerBridge: AndroidPowerBridge? = null
    private val startupCoordinator = AndroidStartupCoordinator(
        lifecycleCoordinator = lifecycleCoordinator,
        notifyLowMemoryWarning = { flutterEngine?.dartExecutor?.notifyLowMemoryWarning() },
        installBaselineProfile = ::installBaselineProfileIfNeeded,
        loadNativeLibrary = ::loadNativeLibraryIfNeeded,
    )

    private var audioFocusController: AndroidAudioFocusController? = null
    private var speechDictation: AndroidSpeechDictation? = null
    private var micCapture: AndroidMicCapture? = null
    private var ttsController: AndroidTtsController? = null
    private var audioPlayer: AndroidAudioPlayer? = null
    private var notificationSoundPlayer: AndroidNotificationSoundPlayer? = null

    internal val mirrorSyncScheduleCountForTest = AtomicInteger(0)
    internal val hostMemoryTrimCountForTest: AtomicInteger get() = startupCoordinator.hostMemoryTrimCountForTest
    internal var lowMemoryWarningHookForTest: (() -> Unit)?
        get() = startupCoordinator.lowMemoryWarningHookForTest
        set(value) { startupCoordinator.lowMemoryWarningHookForTest = value }
    internal var gcHookForTest: (() -> Unit)?
        get() = startupCoordinator.gcHookForTest
        set(value) { startupCoordinator.gcHookForTest = value }
    internal val isAudioPlayerInitializedForTest: Boolean get() = audioPlayer != null
    internal val isFilePickerHostInitializedForTest: Boolean get() = filePickerHost != null
    internal val isPowerBridgeInitializedForTest: Boolean get() = powerBridge != null

    private fun obtainFilePickerHost(): AndroidFilePickerHost =
        filePickerHost ?: AndroidFilePickerHost(
            activity = this,
            lifecycleCoordinator = lifecycleCoordinator,
            launchForResult = ::launchForResult,
        ).also { filePickerHost = it }

    private fun obtainPowerBridge(): AndroidPowerBridge =
        powerBridge ?: AndroidPowerBridge(
            activity = this,
            lifecycleCoordinator = lifecycleCoordinator,
        ).also { powerBridge = it }

    private fun obtainAudioFocusController(): AndroidAudioFocusController =
        audioFocusController ?: AndroidAudioFocusController(
            context = applicationContext,
            mainHandler = lifecycleCoordinator.handler,
        ).also { audioFocusController = it }

    private fun obtainAudioPlayer(): AndroidAudioPlayer =
        audioPlayer ?: AndroidAudioPlayer(
            cacheDirProvider = { cacheDir },
            ioExecutor = lifecycleCoordinator.asGuardedExecutor(),
            mainHandler = lifecycleCoordinator.handler,
            onPlaybackFailed = { mediaPlaybackFailed(null) },
            audioFocusController = obtainAudioFocusController(),
            onPlaybackProgress = { positionMs, durationMs, isPlaying ->
                lifecycleCoordinator.invokeChannelMethod(
                    HOST_CHANNEL,
                    AndroidHostContract.CALLBACK_MEDIA_PLAYBACK_PROGRESS,
                    mapOf(
                        "positionMs" to positionMs,
                        "durationMs" to durationMs,
                        "isPlaying" to isPlaying,
                    ),
                )
            },
            onPlaybackCompleted = {
                lifecycleCoordinator.invokeChannelMethod(
                    HOST_CHANNEL,
                    AndroidHostContract.CALLBACK_MEDIA_PLAYBACK_COMPLETED,
                    null,
                )
            },
            onPlaybackFailedWithDetail = { detail ->
                mediaPlaybackFailed(detail)
            },
        ).also { audioPlayer = it }

    private fun obtainNotificationSoundPlayer(): AndroidNotificationSoundPlayer =
        notificationSoundPlayer ?: AndroidNotificationSoundPlayer(
            appContext = applicationContext,
            mainHandler = lifecycleCoordinator.handler,
        ).also { notificationSoundPlayer = it }

    private fun obtainTtsController(): AndroidTtsController =
        ttsController ?: AndroidTtsController(
            appContext = applicationContext,
            lifecycleCoordinator = lifecycleCoordinator,
            audioFocusController = obtainAudioFocusController(),
        ).also { ttsController = it }

    private fun obtainMicCapture(): AndroidMicCapture =
        micCapture ?: AndroidMicCapture(
            activity = this,
            requestAudioPermission = {
                requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQ_PERM_MIC)
            },
            onPcmChunk = { pcmBytes ->
                lifecycleCoordinator.invokeChannelMethod(
                    HOST_CHANNEL,
                    AndroidHostContract.CALLBACK_MIC_PCM_CHUNK,
                    pcmBytes,
                )
            },
            audioFocusController = obtainAudioFocusController(),
        ).also { micCapture = it }

    private fun obtainSpeechDictation(): AndroidSpeechDictation =
        speechDictation ?: AndroidSpeechDictation(
            activity = this,
            requestAudioPermission = {
                requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQ_PERM_SPEECH)
            },
            onPartialResult = { text ->
                lifecycleCoordinator.invokeChannelMethod(
                    HOST_CHANNEL,
                    AndroidHostContract.CALLBACK_DICTATION_PARTIAL,
                    text,
                )
            },
        ).also { speechDictation = it }

    @Suppress("DEPRECATION")
    private fun launchForResult(intent: Intent, requestCode: Int) {
        startActivityForResult(intent, requestCode)
    }

    @Deprecated("Deprecated in Java")
    @Suppress("DEPRECATION")
    public override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        when (requestCode) {
            REQ_PLAY_VIDEO -> {
                if (resultCode != Activity.RESULT_OK) mediaPlaybackFailed()
                return
            }
            REQ_PICK_FOLDER -> {
                obtainFilePickerHost().handlePickFolderResult(resultCode, data)
                return
            }
            REQ_PICK_FILE -> {
                obtainFilePickerHost().handlePickFileResult(resultCode, data)
                return
            }
            REQ_SAVE_FILE -> {
                obtainFilePickerHost().handleSaveFileResult(resultCode, data)
                return
            }
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        val granted = grantResults.isNotEmpty() &&
            grantResults[0] == PackageManager.PERMISSION_GRANTED
        when (requestCode) {
            REQ_PERM_SPEECH -> {
                speechDictation?.onPermissionResult(granted)
                return
            }
            REQ_PERM_MIC -> {
                micCapture?.onPermissionResult(granted)
                return
            }
            REQ_PERM_TERMUX -> {
                powerBridge?.handleTermuxPermissionResult(granted)
                return
            }
            REQ_PERM_NOTIFICATION -> {
                powerBridge?.handleNotificationPermissionResult(granted)
                return
            }
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        if (savedInstanceState != null) {
            obtainFilePickerHost().restorePendingState(savedInstanceState)
        }
        if (intent?.action == Intent.ACTION_SEND) {
            obtainFilePickerHost().handleIncomingShareIntent(intent)
        }
        if (savedInstanceState == null &&
            intent?.hasExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID) == true
        ) {
            obtainFilePickerHost().handleIncomingOpenThreadIntent(intent)
        }
    }

    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        if (lifecycleCoordinator.isDestroyed || isDestroyed || isFinishing) return
        startupCoordinator.onFlutterUiDisplayed(applicationContext) {
            obtainFilePickerHost().listenForDrops()
        }
    }

    override fun onFlutterUiNoLongerDisplayed() {}

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        if (intent.action == Intent.ACTION_SEND) {
            obtainFilePickerHost().handleIncomingShareIntent(intent)
        }
        if (intent.hasExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID)) {
            obtainFilePickerHost().handleIncomingOpenThreadIntent(intent)
        }
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        filePickerHost?.saveInstanceState(outState)
    }

    override fun onStop() {
        micCapture?.stop()
        scheduleMirrorSyncAll()
        super.onStop()
    }

    // Bistre declares zero Android Flutter plugins, and FlutterActivity.configureFlutterEngine
    // only invokes GeneratedPluginRegister.registerGeneratedPlugins; omit super to skip reflection.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        registerMethodChannels(flutterEngine.dartExecutor.binaryMessenger)
    }

    internal fun registerMethodChannels(messenger: BinaryMessenger) {
        val router = AndroidHostChannelRouter(
            activity = this,
            lifecycleCoordinator = lifecycleCoordinator,
            obtainPowerBridge = ::obtainPowerBridge,
            obtainFilePickerHost = ::obtainFilePickerHost,
            consumePendingSharedText = ::consumePendingSharedText,
            consumePendingHandoffs = ::consumePendingHandoffs,
            startupCoordinator = startupCoordinator,
            obtainTtsController = ::obtainTtsController,
            obtainAudioPlayer = ::obtainAudioPlayer,
            obtainNotificationSoundPlayer = ::obtainNotificationSoundPlayer,
            obtainMicCapture = ::obtainMicCapture,
            obtainSpeechDictation = ::obtainSpeechDictation,
            stopAudioAndTts = {
                ttsController?.stop()
                audioPlayer?.stop()
            },
            stopMicCapture = { micCapture?.stop() },
            stopSpeechDictation = { speechDictation?.stop() },
            playVideo = ::playVideo,
            ensureTlsVerifierInitialized = ::ensureTlsVerifierInitialized,
        )
        activePowerChannel = router.registerAll(messenger)
    }

    override fun onDestroy() {
        filePickerHost?.destroy()
        filePickerHost = null
        speechDictation?.destroy()
        speechDictation = null
        micCapture?.destroy()
        micCapture = null
        powerBridge?.destroy()
        powerBridge = null
        startupCoordinator.destroy()
        ttsController?.destroy()
        ttsController = null
        audioPlayer?.destroy()
        audioPlayer = null
        notificationSoundPlayer?.destroy()
        notificationSoundPlayer = null
        audioFocusController?.destroy()
        audioFocusController = null
        val ownPowerChannel = lifecycleCoordinator.channel(POWER_CHANNEL)
        if (activePowerChannel === ownPowerChannel) {
            activePowerChannel = null
        }
        lifecycleCoordinator.destroy()
        super.onDestroy()
    }

    internal fun handleIncomingShareIntent(incoming: Intent?): Boolean =
        if (incoming?.action == Intent.ACTION_SEND) {
            obtainFilePickerHost().handleIncomingShareIntent(incoming)
        } else {
            false
        }

    internal fun handleIncomingOpenThreadIntent(incoming: Intent?): Boolean =
        if (incoming?.hasExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID) == true) {
            obtainFilePickerHost().handleIncomingOpenThreadIntent(incoming)
        } else {
            false
        }

    internal fun consumePendingHandoffs(): List<Map<String, Any>> =
        filePickerHost?.consumePendingHandoffs() ?: emptyList()

    internal fun consumePendingSharedText(): String? =
        filePickerHost?.consumePendingSharedText()

    internal fun deliverPickerResult(cb: MethodChannel.Result?, kind: String, path: String?) =
        obtainFilePickerHost().deliverPickerResult(cb, kind, path)

    internal fun showCompletionNotification(
        title: String,
        body: String,
        playSound: Boolean,
        urgency: String = "normal",
        threadId: String? = null,
    ): Boolean = obtainPowerBridge().showCompletionNotification(
        title = title,
        body = body,
        playSound = playSound,
        urgency = urgency,
        threadId = threadId,
    )

    internal fun setHostChannelForTest(channel: MethodChannel?) {
        if (channel == null) {
            lifecycleCoordinator.unregisterChannel(HOST_CHANNEL)
        } else {
            lifecycleCoordinator.registerChannel(HOST_CHANNEL, channel) { _, result ->
                result.notImplemented()
            }
        }
    }

    private fun scheduleMirrorSyncAll() {
        mirrorSyncScheduleCountForTest.incrementAndGet()
        val appContext = applicationContext
        lifecycleCoordinator.executeIo {
            val reports = SafWorkspaceMirror.syncAllMirrors(appContext)
            val conflicted = reports.filter { it.conflicts.isNotEmpty() || it.error != null }
            if (conflicted.isNotEmpty()) {
                lifecycleCoordinator.invokeChannelMethod(
                    HOST_CHANNEL,
                    AndroidHostContract.CALLBACK_WORKSPACE_SYNC_RESULT,
                    conflicted.map { it.toMap() },
                )
            }
        }
    }

    private fun playVideo(path: String, title: String): Boolean {
        val intent = Intent(this, VideoActivity::class.java)
            .putExtra(VideoActivity.EXTRA_PATH, path)
            .putExtra(VideoActivity.EXTRA_TITLE, title)
        return runCatching { launchForResult(intent, REQ_PLAY_VIDEO) }
            .onFailure { Log.w("Bistre", "Video playback failed: ${it.message}. Verify the media file and retry.") }
            .isSuccess
    }

    private fun mediaPlaybackFailed(detail: String? = null) {
        val payload = if (detail.isNullOrBlank()) null else mapOf("message" to detail)
        lifecycleCoordinator.invokeChannelMethod(
            HOST_CHANNEL,
            AndroidHostContract.CALLBACK_MEDIA_PLAYBACK_FAILED,
            payload,
        )
    }

    companion object {
        private const val HOST_CHANNEL = AndroidHostContract.DESKTOP_HOST_CHANNEL
        private const val POWER_CHANNEL = AndroidHostContract.POWER_GUARD_CHANNEL

        internal const val REQ_PLAY_VIDEO = 1001
        internal const val REQ_PICK_FOLDER = 1002
        internal const val REQ_PICK_FILE = 1003
        internal const val REQ_SAVE_FILE = 1004
        internal const val REQ_PERM_SPEECH = 1005
        internal const val REQ_PERM_MIC = 1006
        internal const val REQ_PERM_TERMUX = 1007
        internal const val REQ_PERM_NOTIFICATION = 1008

        @Volatile
        private var activePowerChannel: MethodChannel? = null

        @Volatile
        private var nativeLibraryLoaded: Boolean = false

        @Volatile
        private var tlsVerifierInitialized: Boolean = false

        @Volatile
        internal var nativeLibLoadHook: (() -> Unit)? = null

        @Volatile
        internal var tlsVerifierInitHook: ((Context) -> Boolean)? = null

        @Volatile
        internal var profileInstallHook: ((Context) -> Unit)? = null

        internal val isNativeLibraryLoadedForTest: Boolean
            get() = nativeLibraryLoaded

        internal val isTlsVerifierInitializedForTest: Boolean
            get() = tlsVerifierInitialized

        internal fun resetTlsVerifierStateForTest() {
            synchronized(this) {
                nativeLibraryLoaded = false
                nativeLibLoadHook = null
                tlsVerifierInitialized = false
                tlsVerifierInitHook = null
                profileInstallHook = null
            }
        }

        internal fun loadNativeLibraryIfNeeded() {
            if (nativeLibraryLoaded) return
            synchronized(this) {
                if (nativeLibraryLoaded) return
                val hook = nativeLibLoadHook
                if (hook != null) {
                    hook()
                } else {
                    val dlopenStartMs = SystemClock.elapsedRealtime()
                    System.loadLibrary("bistre_ffi")
                    val dlopenDurMs = SystemClock.elapsedRealtime() - dlopenStartMs
                    Log.i(
                        "BistrePerf",
                        "[BISTRE_PERF] phase=ffi_dlopen epoch_ms=${System.currentTimeMillis()} dur_ms=$dlopenDurMs",
                    )
                }
                SafWorkspaceMirror.markNativeLibraryLoaded()
                nativeLibraryLoaded = true
            }
        }

        private fun installBaselineProfileIfNeeded(appContext: Context) {
            val hook = profileInstallHook
            if (hook != null) {
                hook(appContext)
                return
            }
            ProfileInstaller.writeProfile(
                appContext,
                { it.run() },
                object : ProfileInstaller.DiagnosticsCallback {
                    override fun onDiagnosticReceived(code: Int, data: Any?) {}
                    override fun onResultReceived(code: Int, data: Any?) {}
                },
            )
        }

        internal fun setActivePowerChannelForTest(channel: MethodChannel?) {
            activePowerChannel = channel
        }

        @JvmStatic
        private external fun nativeRegisterClassLoader(classLoader: ClassLoader): Boolean

        /**
         * Ensures the native library (and lazy Android HTTP/TLS JNI classloader) is initialized
         * fail-closed: throws [TlsVerifierInitException] if loading `bistre_ffi` or registration fails.
         */
        internal fun ensureTlsVerifierInitialized(context: Context) {
            if (tlsVerifierInitialized) return
            synchronized(this) {
                if (tlsVerifierInitialized) return
                val appContext = context.applicationContext
                val ok = try {
                    val hook = tlsVerifierInitHook
                    if (hook != null) {
                        hook(appContext)
                    } else {
                        loadNativeLibraryIfNeeded()
                        if (nativeLibLoadHook == null) {
                            nativeRegisterClassLoader(appContext.classLoader)
                        } else {
                            true
                        }
                    }
                } catch (err: Throwable) {
                    Log.e("Bistre", "Android TLS verifier init failed: ${err.javaClass.simpleName}: ${err.message}")
                    throw TlsVerifierInitException(
                        "TLS verifier initialization failed: ${err.javaClass.simpleName}. Restart the app and retry.",
                        err,
                    )
                }
                if (!ok) {
                    Log.e("Bistre", "Android TLS verifier init returned false; failing closed")
                    throw TlsVerifierInitException(
                        "TLS verifier initialization failed: Native bridge returned false. Restart the app and retry.",
                    )
                }
                tlsVerifierInitialized = true
            }
        }

        /**
         * Emits a power/lifecycle event to the attached Flutter channel. Returns `false` when no
         * Flutter channel is attached so callers (such as [AgentRecoveryJobService]) can retry.
         */
        fun emitPowerEvent(eventKind: String): Boolean {
            val ch = activePowerChannel ?: return false
            Handler(Looper.getMainLooper()).post {
                runCatching {
                    ch.invokeMethod(
                        AndroidHostContract.CALLBACK_POWER_EVENT,
                        mapOf(AndroidHostContract.POWER_EVENT_KEY_EVENT to eventKind),
                    )
                }
            }
            return true
        }
    }
}
