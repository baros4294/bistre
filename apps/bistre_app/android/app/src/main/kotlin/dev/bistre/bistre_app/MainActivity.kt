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
import android.os.PowerManager
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.Settings
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import android.view.DragEvent
import androidx.activity.result.contract.ActivityResultContracts
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import io.flutter.embedding.android.FlutterFragmentActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.Locale
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import java.util.concurrent.atomic.AtomicBoolean

/** Thrown when `rustls-platform-verifier` Android JNI initialization fails (`A-110` fail-closed). */
class TlsVerifierInitException(
    message: String,
    cause: Throwable? = null,
) : IllegalStateException(message, cause)

class MainActivity : FlutterFragmentActivity() {
    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingPickFileResult: MethodChannel.Result? = null
    private var pendingSaveFileResult: MethodChannel.Result? = null
    private var pendingSaveDefaultName: String = "bistre-export.bin"
    private var pendingPickerKind: String? = null
    private var pendingPickerRecoveredPath: String? = null
    private val pendingExportUris = ConcurrentHashMap<String, Uri>()
    private var pendingSharedText: String? = null
    private var activeAppLocaleTag: String? = null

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
    private var hostChannel: MethodChannel? = null
    private val activityDestroyed = AtomicBoolean(false)
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "bistre-android-io").apply { isDaemon = true }
    }
    private lateinit var audioPlayer: AndroidAudioPlayer
    private var prewarmedVaultKey: Future<Result<ByteArray>>? = null

    private val playVideoLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        if (result.resultCode != Activity.RESULT_OK) mediaPlaybackFailed()
    }

    private val pickFolderLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val cb = pendingFolderResult
        pendingFolderResult = null
        pendingPickerKind = null
        val uri = if (result.resultCode == Activity.RESULT_OK) result.data?.data else null
        if (uri == null) {
            cb?.success(null)
            return@registerForActivityResult
        }
        val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
            Intent.FLAG_GRANT_WRITE_URI_PERMISSION
        runCatching { contentResolver.takePersistableUriPermission(uri, flags) }
            .onFailure { Log.w("Bistre", "takePersistableUriPermission failed: ${it.message}") }
        val appContext = applicationContext
        ioExecutor.execute {
            val mirroredPath = runCatching {
                SafWorkspaceMirror.importTree(appContext, uri).mirrorPath
            }.onFailure { err ->
                Log.w("Bistre", "SAF workspace mirror import failed: ${err.message}")
            }.getOrNull()
            mainHandler.post {
                deliverPickerResult(cb, "folder", mirroredPath)
            }
        }
    }

    private val pickFileLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val cb = pendingPickFileResult
        pendingPickFileResult = null
        pendingPickerKind = null
        val uri = if (result.resultCode == Activity.RESULT_OK) result.data?.data else null
        if (uri == null) {
            cb?.success(null)
            return@registerForActivityResult
        }
        val appContext = applicationContext
        ioExecutor.execute {
            val path = SharedFiles.copyUriToNamedCacheFile(
                appContext,
                uri,
                SharedFiles.SAF_PICKED_DIR,
            )
            mainHandler.post { deliverPickerResult(cb, "file", path) }
        }
    }

    private val saveFileLauncher = registerForActivityResult(
        ActivityResultContracts.StartActivityForResult(),
    ) { result ->
        val cb = pendingSaveFileResult
        val defaultName = pendingSaveDefaultName
        pendingSaveFileResult = null
        pendingPickerKind = null
        val uri = if (result.resultCode == Activity.RESULT_OK) result.data?.data else null
        if (uri == null) {
            cb?.success(null)
            return@registerForActivityResult
        }
        val staged = SharedFiles.stageExportFile(applicationContext, defaultName)
        if (staged == null) {
            runCatching { DocumentsContract.deleteDocument(contentResolver, uri) }
            deliverPickerResult(cb, "save", null)
        } else {
            pendingExportUris[staged.absolutePath] = uri
            deliverPickerResult(cb, "save", staged.absolutePath)
        }
    }

    private val speechPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        speechDictation?.onPermissionResult(granted)
    }

    private val micCapturePermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
        micCapture?.onPermissionResult(granted)
    }

    private val termuxPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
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
        cb?.success(map)
    }

    private val notificationPermissionLauncher = registerForActivityResult(
        ActivityResultContracts.RequestPermission(),
    ) { granted ->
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
        cb?.success(currentPowerState())
    }

    override fun onCreate(savedInstanceState: Bundle?) {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        super.onCreate(savedInstanceState)
        activityDestroyed.set(false)
        restorePendingState(savedInstanceState)
        handleIncomingShareIntent(intent)

        audioPlayer = AndroidAudioPlayer(
            cacheDirProvider = { cacheDir },
            ioExecutor = ioExecutor,
            mainHandler = mainHandler,
            onPlaybackFailed = { mediaPlaybackFailed() },
        )

        val appContext = applicationContext
        // Overlap native TLS verifier init (fail-closed) and Keystore unwrap with Flutter boot.
        prewarmedVaultKey = ioExecutor.submit(Callable {
            runCatching {
                ensureTlsVerifierInitialized(appContext)
                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SAF_PICKED_DIR))
                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SAF_EXPORTS_DIR))
                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SHARED_PASTE_DIR))
                pruneStaleAudioTempFiles(appContext.cacheDir)
                SafWorkspaceMirror.pruneStaleTermuxStaging(appContext)
                VaultKeyStore.obtainDataKey(appContext)
            }
        })
    }

    override fun onNewIntent(intent: Intent) {
        super.onNewIntent(intent)
        setIntent(intent)
        handleIncomingShareIntent(intent)
    }

    override fun onSaveInstanceState(outState: Bundle) {
        super.onSaveInstanceState(outState)
        outState.putString(STATE_SAVE_DEFAULT_NAME, pendingSaveDefaultName)
        outState.putString(STATE_PICKER_KIND, pendingPickerKind)
        outState.putString(STATE_PICKER_RECOVERED_PATH, pendingPickerRecoveredPath)
        outState.putString(STATE_SHARED_TEXT, pendingSharedText)
        outState.putString(STATE_ACTIVE_LOCALE, activeAppLocaleTag)
        val keys = ArrayList<String>(pendingExportUris.size)
        val uris = ArrayList<String>(pendingExportUris.size)
        for ((k, v) in pendingExportUris) {
            keys.add(k)
            uris.add(v.toString())
        }
        outState.putStringArrayList(STATE_EXPORT_KEYS, keys)
        outState.putStringArrayList(STATE_EXPORT_URIS, uris)
    }

    override fun onPause() {
        super.onPause()
        scheduleMirrorSyncAll()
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
        pendingPickerKind = savedInstanceState.getString(STATE_PICKER_KIND)
        pendingPickerRecoveredPath = savedInstanceState.getString(STATE_PICKER_RECOVERED_PATH)
        pendingSharedText = savedInstanceState.getString(STATE_SHARED_TEXT)
        activeAppLocaleTag = savedInstanceState.getString(STATE_ACTIVE_LOCALE)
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

    internal fun handleIncomingShareIntent(incoming: Intent?): Boolean {
        if (incoming == null || incoming.action != Intent.ACTION_SEND) return false
        val mime = incoming.type?.lowercase(Locale.ROOT).orEmpty()
        if (!mime.startsWith("text/")) return false
        val shared = incoming.getStringExtra(Intent.EXTRA_TEXT)
            ?.trim()
            ?.take(MAX_SHARED_TEXT_CHARS)
            ?.ifEmpty { null }
            ?: return false
        pendingSharedText = shared
        val ch = hostChannel
        if (ch != null && !activityDestroyed.get()) {
            mainHandler.post {
                if (!activityDestroyed.get()) {
                    ch.invokeMethod("onSharedText", shared)
                }
            }
        }
        return true
    }

    private fun scheduleMirrorSyncAll() {
        if (activityDestroyed.get() || ioExecutor.isShutdown) return
        val appContext = applicationContext
        runCatching {
            ioExecutor.execute {
                val reports = SafWorkspaceMirror.syncAllMirrors(appContext)
                val conflicted = reports.filter { it.conflicts.isNotEmpty() || it.error != null }
                if (conflicted.isNotEmpty() && !activityDestroyed.get()) {
                    mainHandler.post {
                        if (!activityDestroyed.get()) {
                            hostChannel?.invokeMethod(
                                "onWorkspaceSyncResult",
                                conflicted.map { it.toMap() },
                            )
                        }
                    }
                }
            }
        }
    }

    private fun deliverPickerResult(cb: MethodChannel.Result?, kind: String, path: String?) {
        if (cb != null) {
            cb.success(path)
            return
        }
        // Activity was recreated while the system picker was open: persist result for Dart recovery.
        if (path != null) {
            pendingPickerKind = kind
            pendingPickerRecoveredPath = path
            if (!activityDestroyed.get()) {
                hostChannel?.invokeMethod(
                    "onPendingPickerResult",
                    mapOf("kind" to kind, "path" to path),
                )
            }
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

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val powerChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, POWER_CHANNEL)
        activePowerChannel = powerChannel

        powerChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "startAgentService" -> {
                    val count = call.argument<Int>("activeCount") ?: 1
                    val summary = call.argument<String>("summary").orEmpty()
                    val holdLocks = call.argument<Boolean>("holdLocks") ?: true
                    val keepReady = call.argument<Boolean>("keepReady") ?: false
                    val needsMic = call.argument<Boolean>("needsMic") ?: false
                    val needsMediaPlayback = call.argument<Boolean>("needsMediaPlayback") ?: false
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
                            notificationPermissionLauncher.launch(
                                Manifest.permission.POST_NOTIFICATIONS,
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

        val vaultChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, VAULT_CHANNEL)
        vaultChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "obtainDataKey" -> {
                    val pending = prewarmedVaultKey
                    prewarmedVaultKey = null
                    val appContext = applicationContext
                    ioExecutor.execute {
                        val key = if (pending != null) {
                            runCatching { pending.get() }.getOrElse { Result.failure(it) }
                        } else {
                            runCatching {
                                ensureTlsVerifierInitialized(appContext)
                                VaultKeyStore.obtainDataKey(appContext)
                            }
                        }
                        mainHandler.post {
                            deliverVaultKeyResult(result, key)
                        }
                    }
                }
                "recoverResetVaultKey" -> {
                    val appContext = applicationContext
                    ioExecutor.execute {
                        val key = runCatching {
                            ensureTlsVerifierInitialized(appContext)
                            VaultKeyStore.recoverResetVaultKey(appContext)
                        }
                        mainHandler.post {
                            deliverVaultKeyResult(result, key)
                        }
                    }
                }
                else -> result.notImplemented()
            }
        }

        val termuxChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, TERMUX_CHANNEL)
        termuxChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "getStatus" -> result.success(TermuxBridge.statusMap(this))
                "requestPermission" -> {
                    val status = TermuxBridge.statusMap(this)
                    if (status["permissionGranted"] == true) {
                        val map = status.toMutableMap()
                        map["granted"] = true
                        map["status"] = "granted"
                        result.success(map)
                        return@setMethodCallHandler
                    }
                    if (status["installed"] != true || status["permissionDeclared"] != true) {
                        val map = status.toMutableMap()
                        map["granted"] = false
                        map["status"] = if (status["installed"] != true) "not_installed" else "not_declared"
                        result.success(map)
                        return@setMethodCallHandler
                    }
                    pendingTermuxPermResult?.success(
                        status.toMutableMap().apply {
                            this["granted"] = false
                            this["status"] = "cancelled"
                        },
                    )
                    pendingTermuxPermResult = result
                    termuxPermRequestedAtMs = SystemClock.elapsedRealtime()
                    termuxPermissionLauncher.launch(TermuxBridge.PERMISSION)
                }
                "openTermuxApp" -> result.success(TermuxBridge.openTermuxApp(this))
                "runCommand" -> {
                    val path = call.argument<String>("path") ?: TermuxBridge.TERMUX_BASH
                    val args = call.argument<List<String>>("args") ?: emptyList()
                    val workDir = call.argument<String>("workDir")
                    val started = TermuxBridge.runBackgroundCommand(this, path, args, workDir)
                    result.success(started)
                }
                "runShell" -> {
                    val command = call.argument<String>("command").orEmpty()
                    val workDir = call.argument<String>("workDir")
                    val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong()) ?: 30_000L
                    TermuxBridge.runShellCommand(this, command, workDir, timeoutMs) { response ->
                        mainHandler.post { result.success(response) }
                    }
                }
                else -> result.notImplemented()
            }
        }

        val hostChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, HOST_CHANNEL)
        this.hostChannel = hostChannel
        listenForDrops(hostChannel)
        hostChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "clipboardAttachments" -> {
                    val clip = SharedFiles.readPrimaryClip(this)
                    if (clip == null) {
                        result.success(mapOf("files" to emptyList<String>()))
                    } else {
                        val appContext = applicationContext
                        ioExecutor.execute {
                            val files = SharedFiles.copyClip(appContext, clip)
                            mainHandler.post { result.success(mapOf("files" to files)) }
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
                    pendingPickerKind = "folder"
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                        addFlags(
                            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
                        )
                    }
                    runCatching { pickFolderLauncher.launch(intent) }
                        .onFailure {
                            pendingFolderResult = null
                            pendingPickerKind = null
                            result.success(null)
                        }
                }
                "syncWorkspaceMirror" -> {
                    val targetPath = call.argument<String>("path")?.trim().orEmpty()
                    val appContext = applicationContext
                    ioExecutor.execute {
                        val payload: Any = if (targetPath.isNotEmpty()) {
                            SafWorkspaceMirror.syncMirrorToSaf(appContext, targetPath).toMap()
                        } else {
                            val reports = SafWorkspaceMirror.syncAllMirrors(appContext)
                            mapOf(
                                "ok" to reports.all { it.ok },
                                "reports" to reports.map { it.toMap() },
                            )
                        }
                        mainHandler.post { result.success(payload) }
                    }
                }
                "getWorkspaceMirrorStatus" -> {
                    result.success(SafWorkspaceMirror.mirrorStatusSummary(applicationContext))
                }
                "pickLocalFile" -> {
                    pendingPickFileResult?.success(null)
                    pendingPickFileResult = result
                    pendingPickerKind = "file"
                    val filterSpec = call.argument<String>("filterSpec").orEmpty()
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT).apply {
                        addCategory(Intent.CATEGORY_OPENABLE)
                        type = resolvePickMimeType(filterSpec)
                    }
                    runCatching { pickFileLauncher.launch(intent) }
                        .onFailure {
                            pendingPickFileResult = null
                            pendingPickerKind = null
                            result.success(null)
                        }
                }
                "saveLocalFile" -> {
                    pendingSaveFileResult?.success(null)
                    pendingSaveFileResult = result
                    pendingPickerKind = "save"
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
                    runCatching { saveFileLauncher.launch(intent) }
                        .onFailure {
                            pendingSaveFileResult = null
                            pendingPickerKind = null
                            result.success(null)
                        }
                }
                "takePendingPickerResult" -> {
                    val path = pendingPickerRecoveredPath
                    val kind = pendingPickerKind
                    pendingPickerRecoveredPath = null
                    pendingPickerKind = null
                    result.success(
                        if (path != null && kind != null) {
                            mapOf("kind" to kind, "path" to path)
                        } else {
                            null
                        },
                    )
                }
                "takePendingSharedText" -> {
                    val text = pendingSharedText
                    pendingSharedText = null
                    result.success(text)
                }
                "setLocale" -> {
                    val localeTag = (call.argument<String>("locale")
                        ?: call.argument<String>("localeTag"))
                        ?.trim()
                        ?.ifEmpty { null }
                    activeAppLocaleTag = localeTag
                    if (ttsReady) {
                        configureTtsLanguage(ttsEngine, activeAppLocaleTag)
                    }
                    result.success(true)
                }
                "commitSavedFile" -> {
                    val path = call.argument<String>("path").orEmpty()
                    val targetUri = pendingExportUris.remove(path)
                    if (path.isEmpty() || targetUri == null) {
                        result.success(false)
                        return@setMethodCallHandler
                    }
                    val appContext = applicationContext
                    ioExecutor.execute {
                        val ok = SharedFiles.commitExportFile(appContext, File(path), targetUri)
                        mainHandler.post { result.success(ok) }
                    }
                }
                "discardSavedFile" -> {
                    val path = call.argument<String>("path").orEmpty()
                    val targetUri = pendingExportUris.remove(path)
                    ioExecutor.execute {
                        if (path.isNotEmpty()) SharedFiles.cleanupExportFile(File(path))
                        if (targetUri != null) {
                            runCatching { DocumentsContract.deleteDocument(contentResolver, targetUri) }
                        }
                        mainHandler.post { result.success(true) }
                    }
                }
                "startMicCapture" -> {
                    val capture = micCapture ?: AndroidMicCapture(
                        activity = this,
                        requestAudioPermission = {
                            micCapturePermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
                        },
                        onPcmChunk = { b64 ->
                            if (!activityDestroyed.get()) {
                                this.hostChannel?.invokeMethod("onMicPcmChunk", b64)
                            }
                        },
                    ).also { micCapture = it }
                    capture.start(result)
                }
                "stopMicCapture" -> {
                    micCapture?.stop()
                    result.success(true)
                }
                "dictateVoiceOnce" -> {
                    val requestedLocale = call.argument<String>("locale") ?: activeAppLocaleTag
                    val engine = speechDictation ?: AndroidSpeechDictation(
                        activity = this,
                        requestAudioPermission = {
                            speechPermissionLauncher.launch(Manifest.permission.RECORD_AUDIO)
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
                    val requestedLocale = call.argument<String>("locale") ?: activeAppLocaleTag
                    if (text.isEmpty()) {
                        result.success(true)
                        return@setMethodCallHandler
                    }
                    speakTextAloudInternal(text, requestedLocale, result)
                }
                "playMediaFile" -> {
                    val path = call.argument<String>("path")
                    val started = path != null && if (call.argument<Boolean>("video") == true) {
                        playVideo(path, call.argument<String>("title") ?: "")
                    } else {
                        audioPlayer.playSound(path)
                    }
                    result.success(started)
                }
                "playWavBytes" -> {
                    val bytes = call.argument<ByteArray>("bytes")
                    val waitForCompletion = call.argument<Boolean>("waitForCompletion") ?: false
                    if (bytes == null || bytes.isEmpty()) {
                        result.success(true)
                        return@setMethodCallHandler
                    }
                    audioPlayer.playWavBytes(bytes, waitForCompletion, result)
                }
                "stopAudioPlayback" -> {
                    activeUtteranceId = null
                    pendingInitText = null
                    pendingInitUtteranceId = null
                    pendingInitLocaleTag = null
                    runCatching { ttsEngine?.stop() }
                    completePendingTts(true)
                    audioPlayer.stop()
                    result.success(true)
                }
                "showNotification" -> {
                    val title = call.argument<String>("title")?.trim()?.ifEmpty { "Bistre" } ?: "Bistre"
                    val body = call.argument<String>("body").orEmpty()
                    val playSound = call.argument<Boolean>("playSound") ?: true
                    result.success(showCompletionNotification(title, body, playSound))
                }
                else -> result.notImplemented()
            }
        }

        pendingSharedText?.let { shared ->
            mainHandler.post {
                if (!activityDestroyed.get()) {
                    hostChannel.invokeMethod("onSharedText", shared)
                }
            }
        }

        MethodChannel(flutterEngine.dartExecutor.binaryMessenger, PHONE_USE_CHANNEL)
            .setMethodCallHandler { call, result ->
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
                            return@setMethodCallHandler
                        }
                        @Suppress("UNCHECKED_CAST")
                        val args = (call.arguments as? Map<String, Any?>) ?: emptyMap()
                        service.executeAction(args) { response ->
                            mainHandler.post { result.success(response) }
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
                    result.success(bytes)
                } finally {
                    bytes.fill(0)
                }
            },
            onFailure = { err ->
                when (err) {
                    is TlsVerifierInitException -> result.error(
                        "tls_verifier_init_failed",
                        err.message,
                        null,
                    )
                    is VaultKeyException -> result.error(
                        err.code,
                        err.message,
                        mapOf("permanent" to err.permanent),
                    )
                    else -> result.error("vault_key", err.javaClass.simpleName, null)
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
                mainHandler.post {
                    if (activityDestroyed.get()) {
                        runCatching { ttsEngine?.shutdown() }
                        ttsEngine = null
                        ttsReady = false
                        completePendingTts(false)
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
                        mainHandler.post {
                            if (!activityDestroyed.get() && id == activeUtteranceId) {
                                completePendingTts(true)
                            }
                        }
                    }
                    @Deprecated("Deprecated in Java")
                    override fun onError(id: String?) {
                        mainHandler.post {
                            if (!activityDestroyed.get() && id == activeUtteranceId) {
                                completePendingTts(false)
                            }
                        }
                    }
                    override fun onError(id: String?, errorCode: Int) {
                        mainHandler.post {
                            if (!activityDestroyed.get() && id == activeUtteranceId) {
                                completePendingTts(false)
                            }
                        }
                    }
                    override fun onStop(id: String?, interrupted: Boolean) {
                        mainHandler.post {
                            if (!activityDestroyed.get() && id == activeUtteranceId) {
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
        activityDestroyed.set(true)
        // Detach drag listener and platform channels so decorView/engine references never leak (`A-166`).
        runCatching { window?.decorView?.setOnDragListener(null) }
        hostChannel?.setMethodCallHandler(null)
        hostChannel = null
        pendingFolderResult?.success(null)
        pendingFolderResult = null
        pendingPickFileResult?.error("ACTIVITY_DESTROYED", "Activity destroyed", null)
        pendingPickFileResult = null
        pendingSaveFileResult?.error("ACTIVITY_DESTROYED", "Activity destroyed", null)
        pendingSaveFileResult = null
        pendingExportUris.clear()
        speechDictation?.destroy()
        speechDictation = null
        micCapture?.destroy()
        micCapture = null
        pendingTermuxPermResult?.success(null)
        pendingTermuxPermResult = null
        pendingNotifPermResult?.success(null)
        pendingNotifPermResult = null
        completePendingTts(false)
        runCatching { ttsEngine?.shutdown() }
        ttsEngine = null
        ttsReady = false
        if (::audioPlayer.isInitialized) {
            audioPlayer.destroy()
        }
        activePowerChannel = null
        prewarmedVaultKey?.cancel(false)
        prewarmedVaultKey = null
        ioExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun configureTtsLanguage(engine: TextToSpeech?, localeTag: String? = activeAppLocaleTag) {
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
        cb?.success(ok)
    }

    private fun playVideo(path: String, title: String): Boolean {
        val intent = Intent(this, VideoActivity::class.java)
            .putExtra(VideoActivity.EXTRA_PATH, path)
            .putExtra(VideoActivity.EXTRA_TITLE, title)
        return runCatching { playVideoLauncher.launch(intent) }
            .onFailure { Log.w("Bistre", "video not played: ${it.message}") }
            .isSuccess
    }

    private fun mediaPlaybackFailed() {
        if (!activityDestroyed.get()) {
            hostChannel?.invokeMethod("onMediaPlaybackFailed", null)
        }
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

    private fun listenForDrops(hostChannel: MethodChannel) {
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
                    ioExecutor.execute {
                        val files = SharedFiles.copyClip(appContext, clip)
                        permissions?.release()
                        if (files.isNotEmpty() && !activityDestroyed.get()) {
                            mainHandler.post {
                                if (!activityDestroyed.get()) {
                                    hostChannel.invokeMethod("onFilesDropped", files)
                                }
                            }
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
        private const val HOST_CHANNEL = "bistre/desktop_host"
        private const val PHONE_USE_CHANNEL = "bistre/phone_use"
        private const val POWER_CHANNEL = "dev.bistre.app/power_guard"
        private const val TERMUX_CHANNEL = "dev.bistre.app/termux"
        private const val VAULT_CHANNEL = "dev.bistre.app/vault_key"
        private const val MAX_SHARED_TEXT_CHARS = 128 * 1024

        private const val STATE_SAVE_DEFAULT_NAME = "bistre.pendingSaveDefaultName"
        private const val STATE_PICKER_KIND = "bistre.pendingPickerKind"
        private const val STATE_PICKER_RECOVERED_PATH = "bistre.pendingPickerRecoveredPath"
        private const val STATE_SHARED_TEXT = "bistre.pendingSharedText"
        private const val STATE_ACTIVE_LOCALE = "bistre.activeAppLocaleTag"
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
        private var tlsVerifierInitialized: Boolean = false

        @Volatile
        internal var tlsVerifierInitHook: ((Context) -> Boolean)? = null

        @JvmStatic
        private external fun nativeInitTlsVerifier(context: Context): Boolean

        internal fun resetTlsVerifierStateForTest() {
            synchronized(this) {
                tlsVerifierInitialized = false
                tlsVerifierInitHook = null
            }
        }

        internal fun setActivePowerChannelForTest(channel: MethodChannel?) {
            activePowerChannel = channel
        }

        /**
         * Initializes `rustls-platform-verifier` fail-closed (`A-110`): throws
         * [TlsVerifierInitException] if loading `bistre_ffi` or JNI verifier init fails.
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
                        System.loadLibrary("bistre_ffi")
                        val initialized = nativeInitTlsVerifier(appContext)
                        if (initialized) {
                            SafWorkspaceMirror.markNativeLibraryLoaded()
                        }
                        initialized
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
         * Flutter channel is attached so callers (such as [AgentRecoveryWorker]) can retry.
         */
        fun emitPowerEvent(eventKind: String): Boolean {
            val ch = activePowerChannel ?: return false
            Handler(Looper.getMainLooper()).post {
                runCatching {
                    ch.invokeMethod("onPowerEvent", mapOf("event" to eventKind))
                }
            }
            return true
        }
    }
}
