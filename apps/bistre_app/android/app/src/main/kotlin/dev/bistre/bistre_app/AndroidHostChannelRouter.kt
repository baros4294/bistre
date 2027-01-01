package dev.bistre.bistre_app

import android.app.Activity
import android.content.Context
import android.os.Build
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel

/**
 * Registers all five Android platform [MethodChannel]s and routes calls to their
 * dedicated controllers without bloating [MainActivity].
 */
internal class AndroidHostChannelRouter(
    private val activity: Activity,
    private val lifecycleCoordinator: AndroidLifecycleCoordinator,
    private val obtainPowerBridge: () -> AndroidPowerBridge,
    private val obtainFilePickerHost: () -> AndroidFilePickerHost,
    private val consumePendingSharedText: () -> String?,
    private val consumePendingHandoffs: () -> List<Map<String, Any>>,
    private val startupCoordinator: AndroidStartupCoordinator,
    private val obtainTtsController: () -> AndroidTtsController,
    private val obtainAudioPlayer: () -> AndroidAudioPlayer,
    private val obtainNotificationSoundPlayer: () -> AndroidNotificationSoundPlayer,
    private val obtainMicCapture: () -> AndroidMicCapture,
    private val obtainSpeechDictation: () -> AndroidSpeechDictation,
    private val stopAudioAndTts: () -> Unit,
    private val stopMicCapture: () -> Unit,
    private val stopSpeechDictation: () -> Unit,
    private val playVideo: (path: String, title: String) -> Boolean,
    private val ensureTlsVerifierInitialized: (Context) -> Unit,
) {
    /** Registers all channels and returns the active power guard channel for event emission. */
    fun registerAll(messenger: BinaryMessenger): MethodChannel {
        val powerChannel = registerPowerChannel(messenger)
        registerVaultChannel(messenger)
        registerTermuxChannel(messenger)
        registerDesktopHostChannel(messenger)
        registerPhoneUseChannel(messenger)
        return powerChannel
    }

    private fun registerPowerChannel(messenger: BinaryMessenger): MethodChannel =
        lifecycleCoordinator.registerChannel(
            AndroidHostContract.POWER_GUARD_CHANNEL,
            MethodChannel(messenger, AndroidHostContract.POWER_GUARD_CHANNEL),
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
                        activity,
                        count,
                        summary,
                        holdLocks,
                        keepReady,
                        needsMic,
                        needsMediaPlayback,
                    )
                    val state = obtainPowerBridge().currentPowerState().toMutableMap()
                    state["started"] = started
                    result.success(state)
                }
                "stopAgentService" -> {
                    BistreAgentService.stop(activity)
                    result.success(obtainPowerBridge().currentPowerState())
                }
                "getPowerState" -> result.success(obtainPowerBridge().currentPowerState())
                "requestNotificationPermission" -> obtainPowerBridge().requestNotificationPermission(result)
                "getMemoryInfo" -> result.success(obtainPowerBridge().memoryInfoMap())
                "requestIgnoreBatteryOptimizations" ->
                    result.success(obtainPowerBridge().requestIgnoreBatteryOptimizations())
                "openAppSettings" -> result.success(obtainPowerBridge().openAppSettings())
                else -> result.notImplemented()
            }
        }

    private fun registerVaultChannel(messenger: BinaryMessenger) {
        lifecycleCoordinator.registerChannel(
            VAULT_CHANNEL,
            MethodChannel(messenger, VAULT_CHANNEL),
        ) { call, result ->
            when (call.method) {
                "obtainDataKey" -> {
                    val appContext = activity.applicationContext
                    lifecycleCoordinator.executeIo {
                        val key = runCatching { VaultKeyStore.obtainDataKey(appContext) }
                        lifecycleCoordinator.postMain {
                            startupCoordinator.deliverVaultKeyResult(result, key)
                        }
                    }
                }
                "ensureTlsVerifierInitialized" -> {
                    val appContext = activity.applicationContext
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
    }

    private fun registerTermuxChannel(messenger: BinaryMessenger) {
        lifecycleCoordinator.registerChannel(
            TERMUX_CHANNEL,
            MethodChannel(messenger, TERMUX_CHANNEL),
        ) { call, result ->
            when (call.method) {
                "getStatus" -> result.success(TermuxBridge.statusMap(activity))
                "requestPermission" -> obtainPowerBridge().requestTermuxPermission(result)
                "openTermuxApp" -> result.success(TermuxBridge.openTermuxApp(activity))
                "runShell" -> {
                    val command = call.argument<String>("command").orEmpty()
                    val workDir = call.argument<String>("workDir")
                    val timeoutMs = (call.argument<Number>("timeoutMs")?.toLong()) ?: 30_000L
                    TermuxBridge.runShellCommand(activity, command, workDir, timeoutMs) { response ->
                        lifecycleCoordinator.postSuccess(result, response)
                    }
                }
                else -> result.notImplemented()
            }
        }
    }

    private fun registerDesktopHostChannel(messenger: BinaryMessenger) {
        lifecycleCoordinator.registerChannel(
            AndroidHostContract.DESKTOP_HOST_CHANNEL,
            MethodChannel(messenger, AndroidHostContract.DESKTOP_HOST_CHANNEL),
        ) { call, result ->
            if (handleDesktopHostFileCall(call, result)) return@registerChannel
            if (handleDesktopHostMediaCall(call, result)) return@registerChannel
            handleDesktopHostLifecycleCall(call, result)
        }
    }

    private fun handleDesktopHostFileCall(call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "getAppDataDir" -> result.success(activity.filesDir.absolutePath)
            "clipboardAttachments" -> {
                val clip = SharedFiles.readPrimaryClip(activity)
                if (clip == null) {
                    result.success(mapOf("files" to emptyList<String>()))
                } else {
                    val appContext = activity.applicationContext
                    lifecycleCoordinator.executeIo {
                        val files = SharedFiles.copyClip(appContext, clip)
                        lifecycleCoordinator.postSuccess(result, mapOf("files" to files))
                    }
                }
            }
            "openFile" -> {
                val path = call.argument<String>("path")
                result.success(path != null && ViewerFiles.openInApp(activity, path))
            }
            "installUpdate" -> {
                val path = call.argument<String>("path")
                result.success(path != null && ViewerFiles.installUpdate(activity, path))
            }
            "openWebLink" -> {
                val url = call.argument<String>("url")
                result.success(url != null && obtainPowerBridge().openWebLink(url))
            }
            "copyPicture" -> {
                val path = call.argument<String>("path")
                result.success(path != null && ViewerFiles.copyPicture(activity, path))
            }
            "pickLocalFolder" -> obtainFilePickerHost().launchPickFolder(result)
            "pickLocalFile" -> {
                val filterSpec = call.argument<String>("filterSpec").orEmpty()
                obtainFilePickerHost().launchPickFile(filterSpec, result)
            }
            "saveLocalFile" -> {
                val defaultName = call.argument<String>("defaultName")
                    ?.trim()
                    ?.ifEmpty { AndroidFilePickerHost.DEFAULT_EXPORT_NAME }
                    ?: AndroidFilePickerHost.DEFAULT_EXPORT_NAME
                val filterSpec = call.argument<String>("filterSpec").orEmpty()
                obtainFilePickerHost().launchSaveFile(defaultName, filterSpec, result)
            }
            "commitSavedFile" -> {
                val path = call.argument<String>("path").orEmpty()
                obtainFilePickerHost().commitSavedFile(path, result)
            }
            "discardSavedFile" -> {
                val path = call.argument<String>("path").orEmpty()
                obtainFilePickerHost().discardSavedFile(path, result)
            }
            else -> return false
        }
        return true
    }

    private fun handleDesktopHostMediaCall(call: MethodCall, result: MethodChannel.Result): Boolean {
        when (call.method) {
            "startMicCapture" -> obtainMicCapture().start(result)
            "stopMicCapture" -> {
                stopMicCapture()
                result.success(true)
            }
            "dictateVoiceOnce" -> {
                val requestedLocale = call.argument<String>("locale")
                obtainSpeechDictation().start(result, requestedLocale)
            }
            "stopVoiceDictation" -> {
                stopSpeechDictation()
                result.success(true)
            }
            "speakTextAloud" -> {
                val text = call.argument<String>("text")?.trim().orEmpty()
                val requestedLocale = call.argument<String>("locale")
                if (text.isEmpty()) {
                    result.success(true)
                } else {
                    obtainTtsController().speak(text, requestedLocale, result)
                }
            }
            "playMediaFile" -> {
                val path = call.argument<String>("path")
                val startPositionMs = call.argument<Number>("startPositionMs")?.toLong() ?: 0L
                val playbackRate = call.argument<Number>("playbackRate")?.toDouble() ?: 1.0
                val started = path != null && if (call.argument<Boolean>("video") == true) {
                    playVideo(path, call.argument<String>("title") ?: "")
                } else {
                    obtainAudioPlayer().playSound(path, startPositionMs, playbackRate)
                }
                result.success(started)
            }
            "pauseAudioPlayback" -> {
                result.success(obtainAudioPlayer().pause())
            }
            "resumeAudioPlayback" -> {
                result.success(obtainAudioPlayer().resume())
            }
            "seekAudioPlayback" -> {
                val positionMs = call.argument<Number>("positionMs")?.toLong() ?: 0L
                result.success(obtainAudioPlayer().seekTo(positionMs))
            }
            "setAudioPlaybackRate" -> {
                val rate = call.argument<Number>("rate")?.toDouble() ?: 1.0
                result.success(obtainAudioPlayer().setPlaybackRate(rate))
            }
            "probeAudioFile" -> {
                val path = call.argument<String>("path").orEmpty()
                val barCount = call.argument<Number>("barCount")?.toInt() ?: 44
                obtainAudioPlayer().probeAudioFile(path, barCount, result)
            }
            "playWavBytes" -> {
                val bytes = call.argument<ByteArray>("bytes")
                val waitForCompletion = call.argument<Boolean>("waitForCompletion") ?: false
                if (bytes == null || bytes.isEmpty()) {
                    result.success(false)
                } else {
                    obtainAudioPlayer().playWavBytes(bytes, waitForCompletion, result)
                }
            }
            AndroidHostContract.METHOD_PLAY_NOTIFICATION_SOUND -> {
                val bytes = call.argument<ByteArray>(AndroidHostContract.ARG_NOTIFICATION_SOUND_BYTES)
                val respectSystemQuiet =
                    call.argument<Boolean>(AndroidHostContract.ARG_RESPECT_SYSTEM_QUIET) ?: false
                if (bytes == null || bytes.isEmpty()) {
                    result.success(false)
                } else {
                    result.success(
                        obtainNotificationSoundPlayer().play(bytes, respectSystemQuiet),
                    )
                }
            }
            "stopAudioPlayback" -> {
                stopAudioAndTts()
                result.success(true)
            }
            else -> return false
        }
        return true
    }

    private fun handleDesktopHostLifecycleCall(call: MethodCall, result: MethodChannel.Result) {
        when (call.method) {
            "showNotification" -> {
                val title = call.argument<String>("title")?.trim()?.ifEmpty { "Bistre" } ?: "Bistre"
                val body = call.argument<String>("body").orEmpty()
                val playSound = call.argument<Boolean>("playSound") ?: true
                val urgency = call.argument<String>("urgency")?.trim()?.ifEmpty { "normal" } ?: "normal"
                val threadId = call.argument<String>("threadId")?.trim()?.ifEmpty { null }
                result.success(
                    obtainPowerBridge().showCompletionNotification(
                        title = title,
                        body = body,
                        playSound = playSound,
                        urgency = urgency,
                        threadId = threadId,
                    ),
                )
            }
            AndroidHostContract.METHOD_CONSUME_PENDING_SHARED_TEXT ->
                result.success(consumePendingSharedText())
            AndroidHostContract.METHOD_CONSUME_PENDING_HANDOFFS ->
                result.success(consumePendingHandoffs())
            AndroidHostContract.METHOD_WAIT_FOR_FIRST_FRAME_DISPLAYED ->
                startupCoordinator.waitForFirstFrameDisplayed(result)
            AndroidHostContract.METHOD_WAIT_FOR_DEFERRED_MAINTENANCE ->
                startupCoordinator.waitForDeferredMaintenance(result)
            AndroidHostContract.METHOD_TRIM_HOST_MEMORY ->
                startupCoordinator.performCoordinatedMemoryTrim(result)
            else -> result.notImplemented()
        }
    }

    private fun registerPhoneUseChannel(messenger: BinaryMessenger) {
        lifecycleCoordinator.registerChannel(
            PHONE_USE_CHANNEL,
            MethodChannel(messenger, PHONE_USE_CHANNEL),
        ) { call, result ->
            when (call.method) {
                "getAccessibilityStatus" -> {
                    val connected = BistrePhoneUseService.instance != null
                    val enabled = connected || BistrePhoneUseService.isEnabledInSettings(activity)
                    result.success(
                        mapOf(
                            "enabled" to enabled,
                            "connected" to connected,
                            "sdkInt" to Build.VERSION.SDK_INT,
                        ),
                    )
                }
                "openAccessibilitySettings" ->
                    result.success(BistrePhoneUseService.openAccessibilitySettings(activity))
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

    companion object {
        const val PHONE_USE_CHANNEL = "bistre/phone_use"
        const val TERMUX_CHANNEL = "dev.bistre.app/termux"
        const val VAULT_CHANNEL = "dev.bistre.app/vault_key"
    }
}
