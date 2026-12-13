package dev.bistre.bistre_app

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.media.MediaPlayer
import android.net.Uri
import android.os.Build
import android.os.Bundle
import android.os.Environment
import android.os.Handler
import android.os.Looper
import android.os.PowerManager
import android.os.SystemClock
import android.provider.DocumentsContract
import android.provider.Settings
import android.util.Log
import android.view.DragEvent
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.core.view.WindowCompat
import java.io.File
import java.util.Locale
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.Future
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.plugin.common.MethodChannel

class MainActivity : FlutterActivity() {
    private var pendingFolderResult: MethodChannel.Result? = null
    private var pendingPickFileResult: MethodChannel.Result? = null
    private var pendingSaveFileResult: MethodChannel.Result? = null
    private var pendingSaveDefaultName: String = "bistre-export.bin"
    private val pendingExportUris = ConcurrentHashMap<String, Uri>()
    private var speechDictation: AndroidSpeechDictation? = null
    private var pendingTermuxPermResult: MethodChannel.Result? = null
    private var termuxPermRequestedAtMs: Long = 0L
    private var pendingNotifPermResult: MethodChannel.Result? = null
    private var notifPermRequestedAtMs: Long = 0L
    private var pendingTtsResult: MethodChannel.Result? = null
    private var activeUtteranceId: String? = null
    private var pendingInitText: String? = null
    private var pendingInitUtteranceId: String? = null
    private var pendingWavResult: MethodChannel.Result? = null
    private var ttsEngine: TextToSpeech? = null
    private var ttsReady: Boolean = false
    private var mediaPlayer: MediaPlayer? = null
    private var currentTempWav: File? = null
    private var hostChannel: MethodChannel? = null
    private val mainHandler = Handler(Looper.getMainLooper())
    private val ioExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "bistre-android-io").apply { isDaemon = true }
    }
    private var prewarmedVaultKey: Future<Result<ByteArray>>? = null

    override fun onCreate(savedInstanceState: Bundle?) {
        WindowCompat.setDecorFitsSystemWindows(window, false)
        super.onCreate(savedInstanceState)
        val appContext = applicationContext
        // Overlap native TLS verifier init and Keystore unwrap with Flutter engine boot so
        // `obtainDataKey` and `DynamicLibrary.open` complete without cold-start stalls.
        prewarmedVaultKey = ioExecutor.submit(Callable {
            ensureTlsVerifierInitialized(appContext)
            SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SAF_PICKED_DIR))
            SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SAF_EXPORTS_DIR))
            SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SHARED_PASTE_DIR))
            runCatching { VaultKeyStore.obtainDataKey(appContext) }
        })
    }

    override fun onActivityResult(requestCode: Int, resultCode: Int, data: Intent?) {
        if (requestCode == REQ_PLAY_VIDEO) {
            if (resultCode != Activity.RESULT_OK) mediaPlaybackFailed()
            return
        }
        if (requestCode == REQ_PICK_FOLDER) {
            val cb = pendingFolderResult
            pendingFolderResult = null
            if (cb != null) {
                val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri != null) {
                    val flags = Intent.FLAG_GRANT_READ_URI_PERMISSION or
                        Intent.FLAG_GRANT_WRITE_URI_PERMISSION
                    runCatching { contentResolver.takePersistableUriPermission(uri, flags) }
                    cb.success(resolveTreeUriPath(uri) ?: uri.toString())
                } else {
                    cb.success(null)
                }
            }
            return
        }
        if (requestCode == REQ_PICK_FILE) {
            val cb = pendingPickFileResult
            pendingPickFileResult = null
            if (cb != null) {
                val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null) {
                    cb.success(null)
                } else {
                    val appContext = applicationContext
                    ioExecutor.execute {
                        val path = SharedFiles.copyUriToNamedCacheFile(
                            appContext,
                            uri,
                            SharedFiles.SAF_PICKED_DIR,
                        )
                        mainHandler.post { cb.success(path) }
                    }
                }
            }
            return
        }
        if (requestCode == REQ_SAVE_FILE) {
            val cb = pendingSaveFileResult
            val defaultName = pendingSaveDefaultName
            pendingSaveFileResult = null
            if (cb != null) {
                val uri = if (resultCode == Activity.RESULT_OK) data?.data else null
                if (uri == null) {
                    cb.success(null)
                } else {
                    val staged = SharedFiles.stageExportFile(applicationContext, defaultName)
                    if (staged == null) {
                        runCatching { DocumentsContract.deleteDocument(contentResolver, uri) }
                        cb.success(null)
                    } else {
                        pendingExportUris[staged.absolutePath] = uri
                        cb.success(staged.absolutePath)
                    }
                }
            }
            return
        }
        super.onActivityResult(requestCode, resultCode, data)
    }

    private fun resolveTreeUriPath(treeUri: Uri): String? {
        return runCatching {
            val docId = DocumentsContract.getTreeDocumentId(treeUri)
            val parts = docId.split(":", limit = 2)
            if (parts.size == 2 && parts[0].equals("primary", ignoreCase = true)) {
                val base = Environment.getExternalStorageDirectory().absolutePath
                if (parts[1].isEmpty()) base else "$base/${parts[1]}"
            } else {
                null
            }
        }.getOrNull()
    }

    override fun onRequestPermissionsResult(
        requestCode: Int,
        permissions: Array<out String>,
        grantResults: IntArray,
    ) {
        val granted = grantResults.isNotEmpty() && grantResults[0] == PackageManager.PERMISSION_GRANTED
        when (requestCode) {
            REQ_RECORD_AUDIO -> {
                speechDictation?.onPermissionResult(granted)
                return
            }
            REQ_TERMUX_PERMISSION -> {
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
                return
            }
            REQ_POST_NOTIFICATIONS -> {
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
                return
            }
        }
        super.onRequestPermissionsResult(requestCode, permissions, grantResults)
    }

    private fun openNotificationSettings() {
        val intent = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
            Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
                putExtra(Settings.EXTRA_APP_PACKAGE, packageName)
            }
        } else {
            Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
                data = Uri.parse("package:$packageName")
            }
        }
        runCatching { startActivity(intent) }
    }

    override fun configureFlutterEngine(flutterEngine: FlutterEngine) {
        super.configureFlutterEngine(flutterEngine)
        val powerChannel = MethodChannel(flutterEngine.dartExecutor.binaryMessenger, POWER_CHANNEL)
        activePowerChannel = powerChannel

        powerChannel.setMethodCallHandler { call, result ->
            when (call.method) {
                "startAgentService" -> {
                    val count = call.argument<Int>("activeCount") ?: 1
                    val summary = call.argument<String>("summary") ?: "AI agent active"
                    val holdLocks = call.argument<Boolean>("holdLocks") ?: true
                    val keepReady = call.argument<Boolean>("keepReady") ?: false
                    BistreAgentService.start(this, count, summary, holdLocks, keepReady)
                    result.success(currentPowerState())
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
                            ActivityCompat.requestPermissions(
                                this,
                                arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                                REQ_POST_NOTIFICATIONS,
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
                    // Keystore (especially StrongBox) calls can take hundreds of ms: consume the
                    // pre-warmed task when available, keeping all work off the UI thread.
                    val pending = prewarmedVaultKey
                    prewarmedVaultKey = null
                    val appContext = applicationContext
                    ioExecutor.execute {
                        val key = if (pending != null) {
                            runCatching { pending.get() }.getOrElse { Result.failure(it) }
                        } else {
                            ensureTlsVerifierInitialized(appContext)
                            runCatching { VaultKeyStore.obtainDataKey(appContext) }
                        }
                        mainHandler.post {
                            key.fold(
                                onSuccess = { bytes ->
                                    try {
                                        result.success(bytes)
                                    } finally {
                                        // Result.success encodes synchronously into the reply buffer.
                                        bytes.fill(0)
                                    }
                                },
                                onFailure = { result.error("vault_key", it.javaClass.simpleName, null) },
                            )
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
                    ActivityCompat.requestPermissions(
                        this,
                        arrayOf(TermuxBridge.PERMISSION),
                        REQ_TERMUX_PERMISSION,
                    )
                }
                "openTermuxApp" -> result.success(TermuxBridge.openTermuxApp(this))
                "runCommand" -> {
                    val path = call.argument<String>("path")
                        ?: "/data/data/com.termux/files/usr/bin/bash"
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
                    // Read primaryClip on the main thread (ClipboardManager uses the main looper),
                    // then stream URI bytes into cache off the UI thread.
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
                    val intent = Intent(Intent.ACTION_OPEN_DOCUMENT_TREE).apply {
                        addFlags(
                            Intent.FLAG_GRANT_READ_URI_PERMISSION or
                                Intent.FLAG_GRANT_WRITE_URI_PERMISSION or
                                Intent.FLAG_GRANT_PERSISTABLE_URI_PERMISSION,
                        )
                    }
                    runCatching { startActivityForResult(intent, REQ_PICK_FOLDER) }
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
                    runCatching { startActivityForResult(intent, REQ_PICK_FILE) }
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
                    runCatching { startActivityForResult(intent, REQ_SAVE_FILE) }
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
                "dictateVoiceOnce" -> {
                    val engine = speechDictation ?: AndroidSpeechDictation(
                        this,
                        REQ_RECORD_AUDIO,
                    ).also { speechDictation = it }
                    engine.start(result)
                }
                "stopVoiceDictation" -> {
                    speechDictation?.stop()
                    result.success(true)
                }
                "speakTextAloud" -> {
                    val text = call.argument<String>("text")?.trim().orEmpty()
                    if (text.isEmpty()) {
                        result.success(true)
                        return@setMethodCallHandler
                    }
                    completePendingTts(true)
                    pendingTtsResult = result
                    val utteranceId = "bistre_tts_${System.nanoTime()}"
                    activeUtteranceId = utteranceId
                    val trimmed = text.take(3500)
                    if (ttsEngine == null) {
                        pendingInitText = trimmed
                        pendingInitUtteranceId = utteranceId
                        val engineRef = TextToSpeech(applicationContext) { status ->
                            mainHandler.post {
                                val queuedText = pendingInitText
                                val queuedId = pendingInitUtteranceId
                                pendingInitText = null
                                pendingInitUtteranceId = null
                                if (status == TextToSpeech.SUCCESS) {
                                    ttsReady = true
                                    configureTtsLanguage(ttsEngine)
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
                                        if (id == activeUtteranceId) completePendingTts(true)
                                    }
                                }
                                @Deprecated("Deprecated in Java")
                                override fun onError(id: String?) {
                                    mainHandler.post {
                                        if (id == activeUtteranceId) completePendingTts(false)
                                    }
                                }
                                override fun onError(id: String?, errorCode: Int) {
                                    mainHandler.post {
                                        if (id == activeUtteranceId) completePendingTts(false)
                                    }
                                }
                                override fun onStop(id: String?, interrupted: Boolean) {
                                    mainHandler.post {
                                        if (id == activeUtteranceId) completePendingTts(true)
                                    }
                                }
                            },
                        )
                        ttsEngine = engineRef
                    } else if (ttsReady) {
                        configureTtsLanguage(ttsEngine)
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
                        // Initialization is still in progress: keep only the latest utterance.
                        pendingInitText = trimmed
                        pendingInitUtteranceId = utteranceId
                    }
                }
                "playMediaFile" -> {
                    val path = call.argument<String>("path")
                    val started = path != null && if (call.argument<Boolean>("video") == true) {
                        playVideo(path, call.argument<String>("title") ?: "")
                    } else {
                        playSound(path)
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
                    completePendingWav(true)
                    if (waitForCompletion) {
                        pendingWavResult = result
                    } else {
                        result.success(true)
                    }
                    val cache = cacheDir
                    ioExecutor.execute {
                        val tmp = runCatching {
                            File.createTempFile("bistre_audio_", ".wav", cache).apply {
                                writeBytes(bytes)
                            }
                        }.getOrNull()
                        if (tmp == null) {
                            mainHandler.post { completePendingWav(false) }
                            return@execute
                        }
                        mainHandler.post {
                            releaseMediaPlayerAndTemp(completePending = false)
                            currentTempWav = tmp
                            runCatching {
                                mediaPlayer = MediaPlayer().apply {
                                    setDataSource(tmp.absolutePath)
                                    setOnPreparedListener { it.start() }
                                    setOnCompletionListener {
                                        it.release()
                                        if (mediaPlayer === it) mediaPlayer = null
                                        if (currentTempWav === tmp) currentTempWav = null
                                        tmp.delete()
                                        completePendingWav(true)
                                    }
                                    setOnErrorListener { player, _, _ ->
                                        player.release()
                                        if (mediaPlayer === player) mediaPlayer = null
                                        if (currentTempWav === tmp) currentTempWav = null
                                        tmp.delete()
                                        mediaPlaybackFailed()
                                        completePendingWav(false)
                                        true
                                    }
                                    prepareAsync()
                                }
                            }.onFailure {
                                if (currentTempWav === tmp) currentTempWav = null
                                tmp.delete()
                                completePendingWav(false)
                            }
                        }
                    }
                }
                "stopAudioPlayback" -> {
                    activeUtteranceId = null
                    pendingInitText = null
                    pendingInitUtteranceId = null
                    runCatching { ttsEngine?.stop() }
                    completePendingTts(true)
                    releaseMediaPlayerAndTemp()
                    result.success(true)
                }
                else -> result.notImplemented()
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
                            Handler(Looper.getMainLooper()).post { result.success(response) }
                        }
                    }
                    else -> result.notImplemented()
                }
            }
    }

    override fun onDestroy() {
        pendingFolderResult?.success(null)
        pendingFolderResult = null
        pendingPickFileResult?.error("ACTIVITY_DESTROYED", "Activity destroyed", null)
        pendingPickFileResult = null
        pendingSaveFileResult?.error("ACTIVITY_DESTROYED", "Activity destroyed", null)
        pendingSaveFileResult = null
        pendingExportUris.clear()
        speechDictation?.destroy()
        speechDictation = null
        pendingTermuxPermResult?.success(null)
        pendingTermuxPermResult = null
        pendingNotifPermResult?.success(null)
        pendingNotifPermResult = null
        completePendingTts(false)
        completePendingWav(false)
        runCatching { ttsEngine?.shutdown() }
        ttsEngine = null
        ttsReady = false
        releaseMediaPlayerAndTemp()
        activePowerChannel = null
        prewarmedVaultKey?.cancel(false)
        prewarmedVaultKey = null
        ioExecutor.shutdownNow()
        super.onDestroy()
    }

    private fun configureTtsLanguage(engine: TextToSpeech?) {
        if (engine == null) return
        val result = engine.setLanguage(Locale.getDefault())
        if (result == TextToSpeech.LANG_MISSING_DATA ||
            result == TextToSpeech.LANG_NOT_SUPPORTED
        ) {
            engine.setLanguage(Locale.US)
        }
    }

    private fun completePendingTts(ok: Boolean) {
        activeUtteranceId = null
        val cb = pendingTtsResult
        pendingTtsResult = null
        cb?.success(ok)
    }

    private fun completePendingWav(ok: Boolean) {
        val cb = pendingWavResult
        pendingWavResult = null
        cb?.success(ok)
    }

    private fun releaseMediaPlayerAndTemp(completePending: Boolean = true) {
        if (completePending) {
            completePendingWav(true)
        }
        runCatching { mediaPlayer?.release() }
        mediaPlayer = null
        val tmp = currentTempWav
        currentTempWav = null
        runCatching { tmp?.delete() }
    }

    /** Plays a sound file Bistre holds; a file that cannot be decoded tells Dart. */
    private fun playSound(path: String): Boolean {
        releaseMediaPlayerAndTemp()
        return runCatching {
            mediaPlayer = MediaPlayer().apply {
                setDataSource(path)
                setOnPreparedListener { it.start() }
                setOnCompletionListener {
                    it.release()
                    if (mediaPlayer === it) mediaPlayer = null
                }
                setOnErrorListener { player, _, _ ->
                    player.release()
                    if (mediaPlayer === player) mediaPlayer = null
                    mediaPlaybackFailed()
                    true
                }
                prepareAsync()
            }
        }.onFailure { Log.w("Bistre", "sound not played: ${it.message}") }.isSuccess
    }

    /** Opens the video in Bistre's own player screen (`VideoActivity`). */
    private fun playVideo(path: String, title: String): Boolean {
        val intent = Intent(this, VideoActivity::class.java)
            .putExtra(VideoActivity.EXTRA_PATH, path)
            .putExtra(VideoActivity.EXTRA_TITLE, title)
        return runCatching { startActivityForResult(intent, REQ_PLAY_VIDEO) }
            .onFailure { Log.w("Bistre", "video not played: ${it.message}") }
            .isSuccess
    }

    private fun mediaPlaybackFailed() {
        hostChannel?.invokeMethod("onMediaPlaybackFailed", null)
    }

    /** Opens an http(s) page in the browser; any other scheme or a link with a login is refused. */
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

    /**
     * Files dragged onto Bistre (split screen, desktop mode) are copied into the cache and sent
     * to Dart as `onFilesDropped`, as Windows does; a text-only drag is left to Flutter.
     */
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
                    ioExecutor.execute {
                        val files = SharedFiles.copyClip(this, clip)
                        permissions?.release()
                        if (files.isNotEmpty()) {
                            mainHandler.post { hostChannel.invokeMethod("onFilesDropped", files) }
                        }
                    }
                    true
                }
                else -> true
            }
        }
    }

    private fun currentPowerState(): Map<String, Any> {
        val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
        val ignoring = pm?.isIgnoringBatteryOptimizations(packageName) == true
        val am = getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        val backgroundRestricted = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            am?.isBackgroundRestricted == true
        } else {
            false
        }
        val notificationsEnabled = NotificationManagerCompat.from(this).areNotificationsEnabled()
        val standbyBucket = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.P) {
            val usm = getSystemService(Context.USAGE_STATS_SERVICE) as? UsageStatsManager
            runCatching { usm?.appStandbyBucket ?: 0 }.getOrDefault(0)
        } else {
            0
        }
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
        private const val REQ_PICK_FOLDER = 42941
        private const val REQ_PLAY_VIDEO = 42943
        private const val REQ_PICK_FILE = 42944
        private const val REQ_SAVE_FILE = 42945
        private const val REQ_RECORD_AUDIO = 42946
        private const val REQ_TERMUX_PERMISSION = 42947
        private const val REQ_POST_NOTIFICATIONS = 42948

        private val IMAGE_ONLY_EXTS = setOf("png", "jpg", "jpeg", "webp", "gif", "bmp", "svg")

        /**
         * Returns `image/*` only when every requested extension is an image. Document, archive,
         * font, and database pickers use `*/*` so Android file managers never gray out `.json`,
         * `.zip`, `.sqlite3`, `.md`, or `.ttf` files served with generic MIME types.
         */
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

        @JvmStatic
        private external fun nativeInitTlsVerifier(context: Context): Boolean

        private fun ensureTlsVerifierInitialized(context: Context) {
            if (tlsVerifierInitialized) return
            synchronized(this) {
                if (tlsVerifierInitialized) return
                runCatching {
                    System.loadLibrary("bistre_ffi")
                    tlsVerifierInitialized = nativeInitTlsVerifier(context.applicationContext)
                }.onFailure { err ->
                    Log.w("Bistre", "Android TLS verifier init failed: ${err.javaClass.simpleName}: ${err.message}")
                }
            }
        }

        fun emitPowerEvent(eventKind: String) {
            val ch = activePowerChannel ?: return
            Handler(Looper.getMainLooper()).post {
                runCatching {
                    ch.invokeMethod("onPowerEvent", mapOf("event" to eventKind))
                }
            }
        }
    }
}
