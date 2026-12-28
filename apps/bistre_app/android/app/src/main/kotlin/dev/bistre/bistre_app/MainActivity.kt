package dev.bistre.bistre_app

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.PendingIntent
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.os.MessageQueue
import android.os.PowerManager
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.Settings
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import android.view.Choreographer
import android.view.DragEvent
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import androidx.profileinstaller.ProfileInstaller
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import java.util.UUID
import java.util.concurrent.CompletableFuture
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger

/** Thrown when native Android HTTP/TLS bridge initialization fails (fail-closed). */
class TlsVerifierInitException(
    message: String,
    cause: Throwable? = null,
) : IllegalStateException(message, cause)

class MainActivity : FlutterActivity() {
    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingPickFileResult: MethodChannel.Result? = null
    private var pendingSaveFileResult: MethodChannel.Result? = null
    private var pendingSaveDefaultName: String = "bistre-export.bin"
    private val pendingExportUris = ConcurrentHashMap<String, Uri>()
    private val handoffLock = Any()
    private val pendingHandoffs = ArrayDeque<HostHandoff>()

    private var speechDictation: AndroidSpeechDictation? = null
    private var micCapture: AndroidMicCapture? = null
    private var pendingTermuxPermResult: MethodChannel.Result? = null
    private var termuxPermRequestedAtMs: Long = 0L
    private var pendingNotifPermResult: MethodChannel.Result? = null
    private var notifPermRequestedAtMs: Long = 0L
    private var pendingTtsResult: MethodChannel.Result? = null
    private var activeUtteranceId: String? = null
    private var pendingInitText: String? = null
    private var pendingInitUtteranceId: String? = null
    private var pendingInitLocaleTag: String? = null
    private var ttsEngine: TextToSpeech? = null
    private var ttsReady: Boolean = false
    internal val lifecycleCoordinator = AndroidLifecycleCoordinator()
    private data class BootstrapPrewarmResult(
        val dataDir: String,
        val vaultKey: Result<ByteArray>,
    )

    private var audioPlayer: AndroidAudioPlayer? = null
    private var prewarmedBootstrap: CompletableFuture<BootstrapPrewarmResult>? = null
    private var firstFrameDrawCompleted: Boolean = false
    private var pendingFirstFrameResult: MethodChannel.Result? = null
    private var deferredMaintenanceIdleHandler: MessageQueue.IdleHandler? = null
    private var deferredMaintenanceCompleted: Boolean = false
    private val pendingDeferredMaintenanceResults = mutableListOf<MethodChannel.Result>()
    internal val mirrorSyncScheduleCountForTest = AtomicInteger(0)
    internal val hostMemoryTrimCountForTest = AtomicInteger(0)
    internal var lowMemoryWarningHookForTest: (() -> Unit)? = null
    internal var postTrimDrainHookForTest: ((Runnable) -> Unit)? = null
    internal val isAudioPlayerInitializedForTest: Boolean
        get() = audioPlayer != null

    private fun obtainAudioPlayer(): AndroidAudioPlayer =
        audioPlayer ?: AndroidAudioPlayer(
            cacheDirProvider = { cacheDir },
            ioExecutor = lifecycleCoordinator.asGuardedExecutor(),
            mainHandler = lifecycleCoordinator.handler,
            onPlaybackFailed = { mediaPlaybackFailed() },
        ).also { audioPlayer = it }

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
                handlePickFolderResult(resultCode, data)
                return
            }
            REQ_PICK_FILE -> {
                handlePickFileResult(resultCode, data)
                return
            }
            REQ_SAVE_FILE -> {
                handleSaveFileResult(resultCode, data)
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
                handleTermuxPermissionResult(granted)
                return
            }
            REQ_PERM_NOTIFICATION -> {
                handleNotificationPermissionResult(granted)
                return
            }
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    private fun handlePickFolderResult(resultCode: Int, data: Intent?) {
        val cb = pendingFolderResult
        pendingFolderResult = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            lifecycleCoordinator.deliverSuccess(cb, null)
            return
        }
        val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
            Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        runCatching { contentResolver.takePersistableUriPermission(uri, flags) }
            .onFailure { Log.w("Bistre", "takePersistableUriPermission failed: ${it.message}") }
        val appContext = applicationContext
        lifecycleCoordinator.executeIo {
            val mirroredPath = runCatching {
                SafWorkspaceMirror.importTree(appContext, uri).mirrorPath
            }.onFailure { err ->
                Log.w("Bistre", "SAF workspace mirror import failed: ${err.message}")
            }.getOrNull()
            lifecycleCoordinator.postMain {
                deliverPickerResult(cb, AndroidHostContract.PICKER_KIND_FOLDER, mirroredPath)
            }
        }
    }

    private fun handlePickFileResult(resultCode: Int, data: Intent?) {
        val cb = pendingPickFileResult
        pendingPickFileResult = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            lifecycleCoordinator.deliverSuccess(cb, null)
            return
        }
        val appContext = applicationContext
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

    private fun handleSaveFileResult(resultCode: Int, data: Intent?) {
        val cb = pendingSaveFileResult
        val defaultName = pendingSaveDefaultName
        pendingSaveFileResult = null
        val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
        if (uri == null) {
            lifecycleCoordinator.deliverSuccess(cb, null)
            return
        }
        val staged = SharedFiles.stageExportFile(applicationContext, defaultName)
        if (staged == null) {
            runCatching { DocumentsContract.deleteDocument(contentResolver, uri) }
            deliverPickerResult(cb, AndroidHostContract.PICKER_KIND_SAVE, null)
        } else {
            pendingExportUris[staged.absolutePath] = uri
            deliverPickerResult(cb, AndroidHostContract.PICKER_KIND_SAVE, staged.absolutePath)
        }
    }

    private fun handleTermuxPermissionResult(granted: Boolean) {
        val cb = pendingTermuxPermResult
        pendingTermuxPermResult = null
        val elapsed = SystemClock.elapsedRealtime() - termuxPermRequestedAtMs
        val rationale = ActivityCompat.shouldShowRequestPermissionRationale(
            this,
            TermuxBridge.PERMISSION,
        )
        val status = when {
            granted -> "granted"
            elapsed < 250L && !rationale -> "settings_or_reinstall"
            else -> "denied"
        }
        val map = TermuxBridge.statusMap(this).toMutableMap()
        map["granted"] = granted
        map["status"] = status
        lifecycleCoordinator.deliverSuccess(cb, map)
    }

    private fun handleNotificationPermissionResult(granted: Boolean) {
        val cb = pendingNotifPermResult
        pendingNotifPermResult = null
        val elapsed = SystemClock.elapsedRealtime() - notifPermRequestedAtMs
        val rationale = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ActivityCompat.shouldShowRequestPermissionRationale(
                this,
                Manifest.permission.POST_NOTIFICATIONS,
            )
        if (!granted && elapsed < 250L && !rationale) {
            openNotificationSettings()
        }
        lifecycleCoordinator.deliverSuccess(cb, currentPowerState())
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        super.onCreate(savedInstanceState)
        WindowCompat.setDecorFitsSystemWindows(window, false)
        restorePendingState(savedInstanceState)
        handleIncomingShareIntent(intent)
        startCreatePrewarm()
    }

    private fun startCreatePrewarm() {
        if (prewarmedBootstrap != null || lifecycleCoordinator.isDestroyed) return
        val appContext = applicationContext
        val nativeLibFuture = lifecycleCoordinator.supplyIoAsync {
            runCatching { loadNativeLibraryIfNeeded() }.onFailure { err ->
                Log.w("Bistre", "native library prewarm skipped: ${err.javaClass.simpleName}")
            }
        } ?: return
        val credentialsFuture = lifecycleCoordinator.supplyIoAsync {
            val vaultKey = runCatching { VaultKeyStore.obtainDataKey(appContext) }
            val dataDir = File(appContext.filesDir, "bistre_data").apply { mkdirs() }.absolutePath
            BootstrapPrewarmResult(dataDir = dataDir, vaultKey = vaultKey)
        } ?: run {
            nativeLibFuture.cancel(false)
            return
        }
        prewarmedBootstrap = nativeLibFuture.thenCombine(credentialsFuture) { _, bundle -> bundle }
    }

    internal fun awaitPrewarmForTest(timeoutMs: Long = 3_000L) {
        prewarmedBootstrap?.get(timeoutMs, TimeUnit.MILLISECONDS)
    }

    override fun onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed()
        if (lifecycleCoordinator.isDestroyed || isDestroyed || isFinishing) return
        if (firstFrameDrawCompleted) return
        firstFrameDrawCompleted = true
        deliverPendingFirstFrameResult()
        listenForDrops()
        dispatchBootstrapReady()
        scheduleDeferredPostDisplayMaintenance(applicationContext)
    }

    private fun dispatchBootstrapReady() {
        val pending = prewarmedBootstrap
        prewarmedBootstrap = null
        if (pending == null) {
            val appContext = applicationContext
            lifecycleCoordinator.executeIo {
                val vaultKey = runCatching { VaultKeyStore.obtainDataKey(appContext) }
                val dataDir = File(appContext.filesDir, "bistre_data").apply { mkdirs() }.absolutePath
                val bundle = BootstrapPrewarmResult(dataDir = dataDir, vaultKey = vaultKey)
                lifecycleCoordinator.postMain {
                    deliverBootstrapReadyOnMain(bundle)
                }
            }
            return
        }
        if (pending.isDone) {
            val bundle = if (pending.isCancelled || pending.isCompletedExceptionally) {
                null
            } else {
                pending.getNow(null)
            }
            deliverBootstrapReadyOnMain(bundle)
            return
        }
        pending.whenComplete { bundle, _ ->
            if (lifecycleCoordinator.isDestroyed) {
                bundle?.vaultKey?.getOrNull()?.fill(0)
                return@whenComplete
            }
            lifecycleCoordinator.postMain {
                deliverBootstrapReadyOnMain(bundle)
            }
        }
    }

    private fun deliverBootstrapReadyOnMain(bundle: BootstrapPrewarmResult?) {
        if (lifecycleCoordinator.isDestroyed) {
            bundle?.vaultKey?.getOrNull()?.fill(0)
            return
        }
        val ch = lifecycleCoordinator.channel(HOST_CHANNEL) ?: run {
            bundle?.vaultKey?.getOrNull()?.fill(0)
            return
        }
        val payload = LinkedHashMap<String, Any?>()
        var keyBytesToWipe: ByteArray? = null
        if (bundle != null) {
            payload[AndroidHostContract.BOOTSTRAP_KEY_DATA_DIR] = bundle.dataDir
            bundle.vaultKey.fold(
                onSuccess = { bytes ->
                    keyBytesToWipe = bytes
                    payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_KEY] = bytes
                },
                onFailure = { err ->
                    when (err) {
                        is VaultKeyException -> {
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_CODE] = err.code
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_PERMANENT] = err.permanent
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_MESSAGE] = err.message
                        }
                        else -> {
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_CODE] = "vault_key"
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_PERMANENT] = false
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_MESSAGE] = err.javaClass.simpleName
                        }
                    }
                },
            )
        }
        try {
            runCatching {
                ch.invokeMethod(AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED, payload)
            }
        } finally {
            keyBytesToWipe?.fill(0)
        }
    }

    private fun scheduleDeferredPostDisplayMaintenance(appContext: Context) {
        lifecycleCoordinator.postMain {
            val idleHandler = MessageQueue.IdleHandler {
                deferredMaintenanceIdleHandler = null
                if (!lifecycleCoordinator.isDestroyed) {
                    lifecycleCoordinator.executeIo {
                        try {
                            runCatching {
                                installBaselineProfileIfNeeded(appContext)
                            }
                            runCatching {
                                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SAF_PICKED_DIR))
                                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SAF_EXPORTS_DIR))
                                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SHARED_PASTE_DIR))
                                pruneStaleAudioTempFiles(appContext.cacheDir)
                                SafWorkspaceMirror.pruneStaleTermuxStaging(appContext)
                            }
                        } finally {
                            lifecycleCoordinator.postMain {
                                markDeferredMaintenanceCompleted()
                            }
                        }
                    }
                }
                false
            }
            deferredMaintenanceIdleHandler = idleHandler
            Looper.myQueue().addIdleHandler(idleHandler)
        }
    }

    private fun markDeferredMaintenanceCompleted() {
        deferredMaintenanceCompleted = true
        if (pendingDeferredMaintenanceResults.isEmpty()) return
        val pending = ArrayList(pendingDeferredMaintenanceResults)
        pendingDeferredMaintenanceResults.clear()
        for (cb in pending) {
            lifecycleCoordinator.deliverSuccess(cb, true)
        }
    }

    private fun performCoordinatedMemoryTrim(result: MethodChannel.Result) {
        hostMemoryTrimCountForTest.incrementAndGet()
        runCatching {
            val hook = lowMemoryWarningHookForTest
            if (hook != null) {
                hook()
            } else {
                flutterEngine?.dartExecutor?.notifyLowMemoryWarning()
            }
        }
        val runGcAndReply = Runnable {
            lifecycleCoordinator.executeIo(
                onRejected = { lifecycleCoordinator.deliverSuccess(result, true) },
            ) {
                try {
                    runCatching {
                        Runtime.getRuntime().gc()
                    }
                } finally {
                    lifecycleCoordinator.postSuccess(result, true)
                }
            }
        }
        val drainHook = postTrimDrainHookForTest
        if (drainHook != null) {
            drainHook(runGcAndReply)
            return
        }
        val scheduledFrame = runCatching {
            Choreographer.getInstance().postFrameCallback { runGcAndReply.run() }
            true
        }.getOrDefault(false)
        if (!scheduledFrame) {
            lifecycleCoordinator.postMain { runGcAndReply.run() }
        }
    }

    private fun deliverPendingFirstFrameResult() {
        val pending = pendingFirstFrameResult ?: return
        pendingFirstFrameResult = null
        lifecycleCoordinator.deliverSuccess(pending, true)
    }

    override fun onFlutterUiNoLongerDisplayed() {}

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingShareIntent(intent)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putString(STATE_SAVE_DEFAULT_NAME, pendingSaveDefaultName)
        val serializedHandoffs = synchronized(handoffLock) {
            ArrayList<String>(pendingHandoffs.size).apply {
                for (handoff in pendingHandoffs) {
                    add(handoff.toJsonString())
                }
            }
        }
        outState.putStringArrayList(STATE_PENDING_HANDOFFS, serializedHandoffs)
        val keys = ArrayList<String>(pendingExportUris.size)
        val uris = ArrayList<String>(pendingExportUris.size)
        for ((k, v) in pendingExportUris) {
            keys.add(k)
            uris.add(v.toString())
        }
        outState.putStringArrayList(STATE_EXPORT_KEYS, keys)
        outState.putStringArrayList(STATE_EXPORT_URIS, uris)
    }

    override fun onStop() {
        micCapture?.stop()
        scheduleMirrorSyncAll()
        super.onStop()
    }

    private fun restorePendingState(savedInstanceState: Bundle?) {
        if (savedInstanceState == null) return
        pendingSaveDefaultName = savedInstanceState.getString(STATE_SAVE_DEFAULT_NAME)
            ?.ifBlank { "bistre-export.bin" } ?: "bistre-export.bin"
        val savedHandoffs = savedInstanceState.getStringArrayList(STATE_PENDING_HANDOFFS)
        if (savedHandoffs != null) {
            synchronized(handoffLock) {
                pendingHandoffs.clear()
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
                    pendingExportUris[keys[i]] = uri
                }
            }
        }
    }

    private fun enqueuePendingHandoffLocked(handoff: HostHandoff) {
        while (pendingHandoffs.size >= AndroidHostContract.MAX_PENDING_HANDOFFS) {
            pendingHandoffs.removeFirst()
        }
        pendingHandoffs.addLast(handoff)
    }

    private fun enqueuePendingHandoff(handoff: HostHandoff) {
        synchronized(handoffLock) {
            enqueuePendingHandoffLocked(handoff)
        }
    }

    private fun removePendingHandoff(handoffId: String) {
        synchronized(handoffLock) {
            pendingHandoffs.removeAll { it.id == handoffId }
        }
    }

    private fun pushPendingHandoff(handoff: HostHandoff) {
        if (lifecycleCoordinator.channel(HOST_CHANNEL) == null || lifecycleCoordinator.isDestroyed) {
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
            val ch = lifecycleCoordinator.channel(HOST_CHANNEL) ?: return@postMain
            when (handoff.kind) {
                AndroidHostContract.HANDOFF_KIND_SHARED_TEXT -> {
                    val text = handoff.payload[AndroidHostContract.HANDOFF_PAYLOAD_KEY_TEXT] ?: return@postMain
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
            }
        }
    }

    internal fun handleIncomingShareIntent(incoming: Intent?): Boolean {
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

    internal fun consumePendingHandoffs(): List<Map<String, Any>> {
        val drained = synchronized(handoffLock) {
            if (pendingHandoffs.isEmpty()) {
                emptyList()
            } else {
                val copy = pendingHandoffs.toList()
                pendingHandoffs.clear()
                copy
            }
        }
        return drained.map { it.toMap() }
    }

    internal fun consumePendingSharedText(): String? {
        synchronized(handoffLock) {
            val idx = pendingHandoffs.indexOfFirst {
                it.kind == AndroidHostContract.HANDOFF_KIND_SHARED_TEXT
            }
            if (idx < 0) return null
            val removed = pendingHandoffs.removeAt(idx)
            return removed.payload[AndroidHostContract.HANDOFF_PAYLOAD_KEY_TEXT]
        }
    }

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

    internal fun deliverPickerResult(cb: MethodChannel.Result?, kind: String, path: String?) {
        if (lifecycleCoordinator.isDestroyed) return
        if (cb != null) {
            lifecycleCoordinator.deliverSuccess(cb, path)
            return
        }
        // Activity was recreated while the system picker was open: buffer and push if attached.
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

    private fun openNotificationSettings() {
        val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
            putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
        }
        runCatching { startActivity(intent) }
    }

    internal fun showCompletionNotification(title: String, body: String, playSound: Boolean): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                this,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) return false
        }
        val nm = NotificationManagerCompat.from(this)
        if (!nm.areNotificationsEnabled()) return false
        BistreAgentService.ensureCompletionChannel(this)
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPending = PendingIntent.getActivity(
            this,
            BistreAgentService.COMPLETION_NOTIFICATION_ID,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = NotificationCompat.Builder(this, BistreAgentService.COMPLETION_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_bistre)
            .setContentTitle(title)
            .setContentText(body)
            .setAutoCancel(true)
            .setSilent(!playSound)
            .setContentIntent(contentPending)
        return runCatching {
            nm.notify(BistreAgentService.COMPLETION_NOTIFICATION_ID, builder.build())
            true
        }.getOrElse { err ->
            Log.w("Bistre", "showCompletionNotification failed: ${err.message}")
            false
        }
    }

    // Bistre declares zero Android Flutter plugins, and FlutterActivity.configureFlutterEngine
    // only invokes GeneratedPluginRegister.registerGeneratedPlugins; omit super to skip reflection.
    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        registerMethodChannels(flutterEngine.dartExecutor.binaryMessenger)
    }

    internal fun registerMethodChannels(messenger: BinaryMessenger) {
        val powerChannel = lifecycleCoordinator.registerChannel(
            POWER_CHANNEL,
            MethodChannel(messenger, POWER_CHANNEL),
        ) { call, result ->
            when (call.method) {
                AndroidHostContract.METHOD_START_AGENT_SERVICE -> {
                    val count = call.argument<Int>(AndroidHostContract.ARG_ACTIVE_COUNT) ?: 1
                    val summary = call.argument<String>(AndroidHostContract.ARG_SUMMARY).orEmpty()
                    val holdLocks = call.argument<Boolean>(AndroidHostContract.ARG_HOLD_LOCKS) ?: true
                    val keepReady = call.argument<Boolean>(AndroidHostContract.ARG_KEEP_READY) ?: false
                    val needsMic = call.argument<Boolean>(AndroidHostContract.ARG_NEEDS_MIC) ?: false
                    val needsMediaPlayback =
                        call.argument<Boolean>(AndroidHostContract.ARG_NEEDS_MEDIA_PLAYBACK) ?: false
                    val started = BistreAgentService.start(
                        this,
                        count,
                        summary,
                        holdLocks,
                        keepReady,
                        needsMic,
                        needsMediaPlayback,
                    )
                    val state = currentPowerState().toMutableMap()
                    state["started"] = started
                    result.success(state)
                }
                "stopAgentService" -> {
                    BistreAgentService.stop(this)
                    result.success(currentPowerState())
                }
                "getPowerState" -> {
                    result.success(currentPowerState())
                }
                "requestNotificationPermission" -> {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                        val granted = ContextCompat.checkSelfPermission(
                            this,
                            Manifest.permission.POST_NOTIFICATIONS,
                        ) == PackageManager.PERMISSION_GRANTED
                        if (granted) {
                            result.success(currentPowerState())
                        } else {
                            pendingNotifPermResult?.success(currentPowerState())
                            pendingNotifPermResult = result
                            notifPermRequestedAtMs = SystemClock.elapsedRealtime()
                            requestPermissions(
                                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                                REQ_PERM_NOTIFICATION,
                            )
                        }
                    } else {
                        if (!NotificationManagerCompat.from(this).areNotificationsEnabled()) {
                            openNotificationSettings()
                        }
                        result.success(currentPowerState())
                    }
                }
                "getMemoryInfo" -> {
                    val am = getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
                    val info = ActivityManager.MemoryInfo()
                    am.getMemoryInfo(info)
                    result.success(
                        mapOf(
                            "lowRamDevice" to am.isLowRamDevice,
                            "totalBytes" to info.totalMem,
                        ),
                    )
                }
                "requestIgnoreBatteryOptimizations" -> {
                    val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
                        data = Uri.parse("package:$packageName")
                    }
                    runCatching { startActivity(intent) }
                    result.success(currentPowerState())
                }
                "openAppSettings" -> {
                    val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                        data = Uri.parse("package:$packageName")
                    }
                    runCatching { startActivity(intent) }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
        activePowerChannel = powerChannel

        lifecycleCoordinator.registerChannel(
            VAULT_CHANNEL,
            MethodChannel(messenger, VAULT_CHANNEL),
        ) { call, result ->
            when (call.method) {
                "obtainDataKey" -> {
                    val pending = prewarmedBootstrap
                    prewarmedBootstrap = null
                    if (pending != null) {
                        pending.whenComplete { bundle, err ->
                            val key = when {
                                bundle != null -> bundle.vaultKey
                                err != null -> Result.failure(err)
                                else -> Result.failure(IllegalStateException("Bootstrap prewarm cancelled"))
                            }
                            lifecycleCoordinator.postMain {
                                deliverVaultKeyResult(result, key)
                            }
                        }
                    } else {
                        val appContext = applicationContext
                        lifecycleCoordinator.executeIo {
                            val key = runCatching {
                                VaultKeyStore.obtainDataKey(appContext)
                            }
                            lifecycleCoordinator.postMain {
                                deliverVaultKeyResult(result, key)
                            }
                        }
                    }
                }
                "ensureTlsVerifierInitialized" -> {
                    val appContext = applicationContext
                    lifecycleCoordinator.executeIo {
                        val initResult = runCatching {
                            ensureTlsVerifierInitialized(appContext)
                            true
                        }
                        lifecycleCoordinator.postMain {
                            initResult.fold(
                                onSuccess = { ok -> lifecycleCoordinator.deliverSuccess(result, ok) },
                                onFailure = { err ->
                                    lifecycleCoordinator.deliverError(
                                        result,
                                        "tls_verifier_init_failed",
                                        err.message ?: err.javaClass.simpleName,
                                        null,
                                    )
                                },
                            )
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        lifecycleCoordinator.registerChannel(
            TERMUX_CHANNEL,
            MethodChannel(messenger, TERMUX_CHANNEL),
        ) { call, result ->
            when (call.method) {
                "getStatus" -> result.success(TermuxBridge.statusMap(this))
                "requestPermission" -> {
                    val status = TermuxBridge.statusMap(this)
                    if (status["permissionGranted"] == true) {
                        val map = status.toMutableMap()
                        map["granted"] = true
                        map["status"] = "granted"
                        result.success(map)
                        return@registerChannel
                    }
                    if (status["installed"] != true || status["permissionDeclared"] != true) {
                        val map = status.toMutableMap()
                        map["granted"] = false
                        map["status"] = if (status["installed"] != true) "not_installed" else "not_declared"
                        result.success(map)
                        return@registerChannel
                    }
                    pendingTermuxPermResult?.success(
                        status.toMutableMap().apply {
                            this["granted"] = false
                            this["status"] = "cancelled"
                        },
                    )
                    pendingTermuxPermResult = result
                    termuxPermRequestedAtMs = SystemClock.elapsedRealtime()
                    requestPermissions(arrayOf(TermuxBridge.PERMISSION), REQ_PERM_TERMUX)
                }
                "openTermuxApp" -> result.success(TermuxBridge.openTermuxApp(this))
                "runShell" -> {
                    val command = call.argument<String>("command").orEmpty()
                    val workDir = call.argument<String>("workDir")
                    val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong()) ?: 30_000L
                    TermuxBridge.runShellCommand(this, command, workDir, timeoutMs) { response ->
                        lifecycleCoordinator.postSuccess(result, response)
                    }
                }
                else -> result.notImplemented()
            }
        }

        lifecycleCoordinator.registerChannel(
            HOST_CHANNEL,
            MethodChannel(messenger, HOST_CHANNEL),
        ) { call, result ->
            when (call.method) {
                "getAppDataDir" -> {
                    result.success(filesDir.absolutePath)
                }
                "clipboardAttachments" -> {
                    val clip = SharedFiles.readPrimaryClip(this)
                    if (clip == null) {
                        result.success(mapOf("files" to emptyList<String>()))
                    } else {
                        val appContext = applicationContext
                        lifecycleCoordinator.executeIo {
                            val files = SharedFiles.copyClip(appContext, clip)
                            lifecycleCoordinator.postSuccess(result, mapOf("files" to files))
                        }
                    }
                }
                "openFile" -> {
                    val path = call.argument<String>("path")
                    result.success(path != null && ViewerFiles.openInApp(this, path))
                }
                "installUpdate" -> {
                    val path = call.argument<String>("path")
                    result.success(path != null && ViewerFiles.installUpdate(this, path))
                }
                "openWebLink" -> {
                    val url = call.argument<String>("url")
                    result.success(url != null && openWebLink(url))
                }
                "copyPicture" -> {
                    val path = call.argument<String>("path")
                    result.success(path != null && ViewerFiles.copyPicture(this, path))
                }
                "pickLocalFolder" -> {
                    pendingFolderResult?.success(null)
                    pendingFolderResult = result
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                        addFlags(
                            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
                        )
                    }
                    runCatching { launchForResult(intent, REQ_PICK_FOLDER) }
                        .onFailure {
                            pendingFolderResult = null
                            result.success(null)
                        }
                }
                "pickLocalFile" -> {
                    pendingPickFileResult?.success(null)
                    pendingPickFileResult = result
                    val filterSpec = call.argument<String>("filterSpec").orEmpty()
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = resolvePickMimeType(filterSpec)
                    }
                    runCatching { launchForResult(intent, REQ_PICK_FILE) }
                        .onFailure {
                            pendingPickFileResult = null
                            result.success(null)
                        }
                }
                "saveLocalFile" -> {
                    pendingSaveFileResult?.success(null)
                    pendingSaveFileResult = result
                    val defaultName = call.argument<String>("defaultName")
                        ?.trim()
                        ?.ifEmpty { "bistre-export.bin" }
                        ?: "bistre-export.bin"
                    val filterSpec = call.argument<String>("filterSpec").orEmpty()
                    pendingSaveDefaultName = defaultName
                    val intent = Intent(Intent.ACTION_CREATE_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = resolveSaveMimeType(defaultName, filterSpec)
                        putExtra(Intent.EXTRA_TITLE, defaultName)
                    }
                    runCatching { launchForResult(intent, REQ_SAVE_FILE) }
                        .onFailure {
                            pendingSaveFileResult = null
                            result.success(null)
                        }
                }
                "commitSavedFile" -> {
                    val path = call.argument<String>("path").orEmpty()
                    val targetUri = pendingExportUris.remove(path)
                    if (path.isEmpty() || targetUri == null) {
                        result.success(false)
                        return@registerChannel
                    }
                    val appContext = applicationContext
                    lifecycleCoordinator.executeIo {
                        val ok = SharedFiles.commitExportFile(appContext, File(path), targetUri)
                        lifecycleCoordinator.postSuccess(result, ok)
                    }
                }
                "discardSavedFile" -> {
                    val path = call.argument<String>("path").orEmpty()
                    val targetUri = pendingExportUris.remove(path)
                    lifecycleCoordinator.executeIo {
                        if (path.isNotEmpty()) SharedFiles.cleanupExportFile(File(path))
                        if (targetUri != null) {
                            runCatching { DocumentsContract.deleteDocument(contentResolver, targetUri) }
                        }
                        lifecycleCoordinator.postSuccess(result, true)
                    }
                }
                "startMicCapture" -> {
                    val capture = micCapture ?: AndroidMicCapture(
                        activity = this,
                        requestAudioPermission = {
                            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQ_PERM_MIC)
                        },
                        onPcmChunk = { b64 ->
                            lifecycleCoordinator.invokeChannelMethod(
                                HOST_CHANNEL,
                                AndroidHostContract.CALLBACK_MIC_PCM_CHUNK,
                                b64,
                            )
                        },
                    ).also { micCapture = it }
                    capture.start(result)
                }
                "stopMicCapture" -> {
                    micCapture?.stop()
                    result.success(true)
                }
                "dictateVoiceOnce" -> {
                    val requestedLocale = call.argument<String>("locale")
                    val engine = speechDictation ?: AndroidSpeechDictation(
                        activity = this,
                        requestAudioPermission = {
                            requestPermissions(arrayOf(Manifest.permission.RECORD_AUDIO), REQ_PERM_SPEECH)
                        },
                    ).also { speechDictation = it }
                    engine.start(result, requestedLocale)
                }
                "stopVoiceDictation" -> {
                    speechDictation?.stop()
                    result.success(true)
                }
                "speakTextAloud" -> {
                    val text = call.argument<String>("text")?.trim().orEmpty()
                    val requestedLocale = call.argument<String>("locale")
                    if (text.isEmpty()) {
                        result.success(true)
                        return@registerChannel
                    }
                    speakTextAloudInternal(text, requestedLocale, result)
                }
                "playMediaFile" -> {
                    val path = call.argument<String>("path")
                    val started = path != null && if (call.argument<Boolean>("video") == true) {
                        playVideo(path, call.argument<String>("title") ?: "")
                    } else {
                        obtainAudioPlayer().playSound(path)
                    }
                    result.success(started)
                }
                "playWavBytes" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val waitForCompletion = call.argument<Boolean>("waitForCompletion") ?: false
                    if (bytes == null || bytes.isEmpty()) {
                        result.success(true)
                        return@registerChannel
                    }
                    obtainAudioPlayer().playWavBytes(bytes, waitForCompletion, result)
                }
                "stopAudioPlayback" -> {
                    activeUtteranceId = null
                    pendingInitText = null
                    pendingInitUtteranceId = null
                    pendingInitLocaleTag = null
                    runCatching { ttsEngine?.stop() }
                    completePendingTts(true)
                    audioPlayer?.stop()
                    result.success(true)
                }
                "showNotification" -> {
                    val title = call.argument<String>("title")?.trim()?.ifEmpty { "Bistre" } ?: "Bistre"
                    val body = call.argument<String>("body").orEmpty()
                    val playSound = call.argument<Boolean>("playSound") ?: true
                    result.success(showCompletionNotification(title, body, playSound))
                }
                AndroidHostContract.METHOD_CONSUME_PENDING_SHARED_TEXT -> {
                    result.success(consumePendingSharedText())
                }
                AndroidHostContract.METHOD_CONSUME_PENDING_HANDOFFS -> {
                    result.success(consumePendingHandoffs())
                }
                AndroidHostContract.METHOD_WAIT_FOR_FIRST_FRAME_DISPLAYED -> {
                    if (firstFrameDrawCompleted) {
                        result.success(true)
                    } else {
                        lifecycleCoordinator.deliverSuccess(pendingFirstFrameResult, true)
                        pendingFirstFrameResult = result
                    }
                }
                AndroidHostContract.METHOD_WAIT_FOR_DEFERRED_MAINTENANCE -> {
                    if (deferredMaintenanceCompleted) {
                        result.success(true)
                    } else {
                        pendingDeferredMaintenanceResults.add(result)
                    }
                }
                AndroidHostContract.METHOD_TRIM_HOST_MEMORY -> {
                    performCoordinatedMemoryTrim(result)
                }
                else -> result.notImplemented()
            }
        }

        lifecycleCoordinator.registerChannel(
            PHONE_USE_CHANNEL,
            MethodChannel(messenger, PHONE_USE_CHANNEL),
        ) { call, result ->
            when (call.method) {
                "getAccessibilityStatus" -> {
                    val connected = BistrePhoneUseService.instance != null
                    val enabled = connected || BistrePhoneUseService.isEnabledInSettings(this)
                    result.success(
                        mapOf(
                            "enabled" to enabled,
                            "connected" to connected,
                            "sdkInt" to Build.VERSION.SDK_INT,
                        ),
                    )
                }
                "openAccessibilitySettings" -> {
                    result.success(BistrePhoneUseService.openAccessibilitySettings(this))
                }
                "phoneUse" -> {
                    val service = BistrePhoneUseService.instance
                    if (service == null) {
                        result.success(
                            mapOf(
                                "ok" to false,
                                "outputText" to "Phone use requires enabling Bistre in Android Accessibility settings.",
                            ),
                        )
                        return@registerChannel
                    }
                    @Suppress("UNCHECKED_CAST")
                    val args = (call.arguments as? Map<String, Any?>) ?: emptyMap()
                    service.executeAction(args) { response ->
                        lifecycleCoordinator.postSuccess(result, response)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun deliverVaultKeyResult(result: MethodChannel.Result, key: Result<ByteArray>) {
        key.fold(
            onSuccess = { bytes ->
                try {
                    lifecycleCoordinator.deliverSuccess(result, bytes)
                } finally {
                    bytes.fill(0)
                }
            },
            onFailure = { err ->
                when (err) {
                    is TlsVerifierInitException -> lifecycleCoordinator.deliverError(
                        result,
                        "tls_verifier_init_failed",
                        err.message,
                        null,
                    )
                    is VaultKeyException -> lifecycleCoordinator.deliverError(
                        result,
                        err.code,
                        err.message,
                        mapOf("permanent" to err.permanent),
                    )
                    else -> lifecycleCoordinator.deliverError(
                        result,
                        "vault_key",
                        err.javaClass.simpleName,
                        null,
                    )
                }
            },
        )
    }

    private fun speakTextAloudInternal(
        text: String,
        localeTag: String?,
        result: MethodChannel.Result,
    ) {
        completePendingTts(true)
        pendingTtsResult = result
        val utteranceId = "bistre_tts_${System.nanoTime()}"
        activeUtteranceId = utteranceId
        val trimmed = text.take(3500)
        if (ttsEngine == null) {
            pendingInitText = trimmed
            pendingInitUtteranceId = utteranceId
            pendingInitLocaleTag = localeTag
            val engineRef = TextToSpeech(applicationContext) { status ->
                lifecycleCoordinator.handler.post {
                    if (lifecycleCoordinator.isDestroyed) {
                        runCatching { ttsEngine?.shutdown() }
                        ttsEngine = null
                        ttsReady = false
                        pendingTtsResult = null
                        return@post
                    }
                    val queuedText = pendingInitText
                    val queuedId = pendingInitUtteranceId
                    val queuedLocale = pendingInitLocaleTag
                    pendingInitText = null
                    pendingInitUtteranceId = null
                    pendingInitLocaleTag = null
                    if (status == TextToSpeech.SUCCESS) {
                        ttsReady = true
                        configureTtsLanguage(ttsEngine, queuedLocale)
                        if (queuedText != null && queuedId != null && queuedId == activeUtteranceId) {
                            val queued = ttsEngine?.speak(
                                queuedText,
                                TextToSpeech.QUEUE_FLUSH,
                                null,
                                queuedId,
                            )
                            if (queued != TextToSpeech.SUCCESS) {
                                completePendingTts(false)
                            }
                        }
                    } else {
                        ttsReady = false
                        runCatching { ttsEngine?.shutdown() }
                        ttsEngine = null
                        completePendingTts(false)
                    }
                }
            }
            engineRef.setOnUtteranceProgressListener(
                object : UtteranceProgressListener() {
                    override fun onStart(id: String?) {}
                    override fun onDone(id: String?) {
                        lifecycleCoordinator.postMain {
                            if (id == activeUtteranceId) {
                                completePendingTts(true)
                            }
                        }
                    }
                    @Deprecated("Deprecated in Java")
                    override fun onError(id: String?) {
                        lifecycleCoordinator.postMain {
                            if (id == activeUtteranceId) {
                                completePendingTts(false)
                            }
                        }
                    }
                    override fun onError(id: String?, errorCode: Int) {
                        lifecycleCoordinator.postMain {
                            if (id == activeUtteranceId) {
                                completePendingTts(false)
                            }
                        }
                    }
                    override fun onStop(id: String?, interrupted: Boolean) {
                        lifecycleCoordinator.postMain {
                            if (id == activeUtteranceId) {
                                completePendingTts(true)
                            }
                        }
                    }
                },
            )
            ttsEngine = engineRef
        } else if (ttsReady) {
            configureTtsLanguage(ttsEngine, localeTag)
            val queued = ttsEngine?.speak(
                trimmed,
                TextToSpeech.QUEUE_FLUSH,
                null,
                utteranceId,
            )
            if (queued != TextToSpeech.SUCCESS) {
                completePendingTts(false)
            }
        } else {
            pendingInitText = trimmed
            pendingInitUtteranceId = utteranceId
            pendingInitLocaleTag = localeTag
        }
    }

    override fun onDestroy() {
        // Detach drag listener and complete any pending synchronous results before tearing down.
        runCatching { window?.decorView?.setOnDragListener(null) }
        lifecycleCoordinator.deliverSuccess(pendingFolderResult, null)
        pendingFolderResult = null
        lifecycleCoordinator.deliverError(pendingPickFileResult, "ACTIVITY_DESTROYED", "Activity destroyed")
        pendingPickFileResult = null
        lifecycleCoordinator.deliverError(pendingSaveFileResult, "ACTIVITY_DESTROYED", "Activity destroyed")
        pendingSaveFileResult = null
        pendingExportUris.clear()
        speechDictation?.destroy()
        speechDictation = null
        micCapture?.destroy()
        micCapture = null
        lifecycleCoordinator.deliverSuccess(pendingTermuxPermResult, null)
        pendingTermuxPermResult = null
        lifecycleCoordinator.deliverSuccess(pendingNotifPermResult, null)
        pendingNotifPermResult = null
        deliverPendingFirstFrameResult()
        completePendingTts(false)
        runCatching { ttsEngine?.shutdown() }
        ttsEngine = null
        ttsReady = false
        audioPlayer?.destroy()
        audioPlayer = null
        val ownPowerChannel = lifecycleCoordinator.channel(POWER_CHANNEL)
        if (activePowerChannel === ownPowerChannel) {
            activePowerChannel = null
        }
        val pendingBootstrap = prewarmedBootstrap
        prewarmedBootstrap = null
        if (pendingBootstrap != null) {
            if (pendingBootstrap.isDone && !pendingBootstrap.isCancelled && !pendingBootstrap.isCompletedExceptionally) {
                pendingBootstrap.getNow(null)?.vaultKey?.getOrNull()?.fill(0)
            } else {
                pendingBootstrap.cancel(false)
                pendingBootstrap.whenComplete { bundle, _ ->
                    bundle?.vaultKey?.getOrNull()?.fill(0)
                }
            }
        }
        deferredMaintenanceIdleHandler?.let {
            runCatching { Looper.getMainLooper().queue.removeIdleHandler(it) }
        }
        deferredMaintenanceIdleHandler = null
        // Atomically mark destroyed, detach all five platform channels, and shut down ioExecutor.
        lifecycleCoordinator.destroy()
        super.onDestroy()
    }

    private fun configureTtsLanguage(engine: TextToSpeech?, localeTag: String? = null) {
        if (engine == null) return
        val requested = localeTag?.trim()?.takeIf { it.isNotEmpty() }?.let {
            Locale.forLanguageTag(it).takeIf { loc -> loc.language.isNotEmpty() }
        }
        val targetLocale = requested ?: Locale.getDefault()
        val result = engine.setLanguage(targetLocale)
        if (result == TextToSpeech.LANG_MISSING_DATA ||
            result == TextToSpeech.LANG_NOT_SUPPORTED
        ) {
            val fallback = engine.setLanguage(Locale.getDefault())
            if (fallback == TextToSpeech.LANG_MISSING_DATA ||
                fallback == TextToSpeech.LANG_NOT_SUPPORTED
            ) {
                engine.setLanguage(Locale.US)
            }
        }
    }

    private fun completePendingTts(ok: Boolean) {
        activeUtteranceId = null
        val cb = pendingTtsResult
        pendingTtsResult = null
        lifecycleCoordinator.deliverSuccess(cb, ok)
    }

    private fun playVideo(path: String, title: String): Boolean {
        val intent = Intent(this, VideoActivity::class.java)
            .putExtra(VideoActivity.EXTRA_PATH, path)
            .putExtra(VideoActivity.EXTRA_TITLE, title)
        return runCatching { launchForResult(intent, REQ_PLAY_VIDEO) }
            .onFailure { Log.w("Bistre", "video not played: ${it.message}") }
            .isSuccess
    }

    private fun mediaPlaybackFailed() {
        lifecycleCoordinator.invokeChannelMethod(
            HOST_CHANNEL,
            AndroidHostContract.CALLBACK_MEDIA_PLAYBACK_FAILED,
            null,
        )
    }

    private fun openWebLink(url: String): Boolean {
        val uri = Uri.parse(url)
        if (uri.scheme !in setOf("http", "https") || uri.host.isNullOrEmpty() || uri.userInfo != null) {
            return false
        }
        val view = Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE)
        return runCatching { startActivity(view) }
            .onFailure { Log.w("Bistre", "link not opened: ${it.message}") }
            .isSuccess
    }

    private fun listenForDrops() {
        window.decorView.setOnDragListener { _, event ->
            when (event.action) {
                DragEvent.ACTION_DRAG_STARTED -> {
                    val desc = event.clipDescription ?: return@setOnDragListener false
                    (0 until desc.mimeTypeCount).any { desc.getMimeType(it) != "text/plain" }
                }
                DragEvent.ACTION_DROP -> {
                    val permissions = requestDragAndDropPermissions(event)
                    val clip = event.clipData
                    val appContext = applicationContext
                    lifecycleCoordinator.executeIo(onRejected = { permissions?.release() }) {
                        val files = SharedFiles.copyClip(appContext, clip)
                        permissions?.release()
                        if (files.isNotEmpty()) {
                            lifecycleCoordinator.invokeChannelMethod(
                                HOST_CHANNEL,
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

    private fun pruneStaleAudioTempFiles(cacheDir: File) {
        val cutoff = System.currentTimeMillis() - 60L * 60L * 1000L
        cacheDir.listFiles()?.forEach { f ->
            if (f.isFile && f.name.startsWith("bistre_audio_") && f.name.endsWith(".wav") &&
                f.lastModified() < cutoff
            ) {
                runCatching { f.delete() }
            }
        }
    }

    private fun currentPowerState(): Map<String, Any> {
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val ignoring = pm?.isIgnoringBatteryOptimizations(packageName) == true
        val am = getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        val backgroundRestricted = am?.isBackgroundRestricted == true
        val notificationsEnabled = NotificationManagerCompat.from(this).areNotificationsEnabled()
        val usm = getSystemService(Context.USAGE_STATS_SERVICE) as? UsageStatsManager
        val standbyBucket = runCatching { usm?.appStandbyBucket ?: 0 }.getOrDefault(0)
        return mapOf(
            "fgsActive" to BistreAgentService.isRunning,
            "batteryUnrestricted" to ignoring,
            "backgroundRestricted" to backgroundRestricted,
            "notificationsEnabled" to notificationsEnabled,
            "standbyBucket" to standbyBucket,
        )
    }

    companion object {
        private const val HOST_CHANNEL = AndroidHostContract.DESKTOP_HOST_CHANNEL
        private const val PHONE_USE_CHANNEL = "bistre/phone_use"
        private const val POWER_CHANNEL = AndroidHostContract.POWER_GUARD_CHANNEL
        private const val TERMUX_CHANNEL = "dev.bistre.app/termux"
        private const val VAULT_CHANNEL = "dev.bistre.app/vault_key"
        private const val MAX_SHARED_TEXT_CHARS = 128 * 1024

        internal const val REQ_PLAY_VIDEO = 1001
        internal const val REQ_PICK_FOLDER = 1002
        internal const val REQ_PICK_FILE = 1003
        internal const val REQ_SAVE_FILE = 1004
        internal const val REQ_PERM_SPEECH = 1005
        internal const val REQ_PERM_MIC = 1006
        internal const val REQ_PERM_TERMUX = 1007
        internal const val REQ_PERM_NOTIFICATION = 1008

        private const val STATE_SAVE_DEFAULT_NAME = "bistre.pendingSaveDefaultName"
        private const val STATE_SHARED_TEXT = "bistre.pendingSharedText"
        private const val STATE_PENDING_HANDOFFS = "bistre.pendingHandoffs"
        private const val STATE_EXPORT_KEYS = "bistre.pendingExportKeys"
        private const val STATE_EXPORT_URIS = "bistre.pendingExportUris"

        private val IMAGE_ONLY_EXTS = setOf("png", "jpg", "jpeg", "webp", "gif", "bmp", "svg")

        private fun resolvePickMimeType(filterSpec: String): String {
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

        private fun resolveSaveMimeType(defaultName: String, filterSpec: String): String {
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

        /**
         * Ensures the native library (and `JNI_OnLoad` HTTP/TLS bridge) is initialized fail-closed:
         * throws [TlsVerifierInitException] if loading `bistre_ffi` or bridge init fails.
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
                        true
                    }
                } catch (err: Throwable) {
                    Log.e("Bistre", "Android TLS verifier init failed: ${err.javaClass.simpleName}: ${err.message}")
                    throw TlsVerifierInitException(
                        "Android TLS platform verifier initialization failed (${err.javaClass.simpleName}).",
                        err,
                    )
                }
                if (!ok) {
                    Log.e("Bistre", "Android TLS verifier init returned false; failing closed")
                    throw TlsVerifierInitException(
                        "Android TLS platform verifier returned false during initialization.",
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
