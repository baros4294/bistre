package dev.bistre.bistre_app

import android.Manifest
import android.app.Activity
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * Background Android speech-to-text controller backed by `SpeechRecognizer` + `RecognitionListener`.
 * Runs entirely behind Bistre's composer pill without launching any foreground speech popup,
 * honors the active in-app locale (`P2-2`), falls back once to on-device offline recognition on
 * network drop or offline start, and guards every async callback with a session generation counter.
 */
class AndroidSpeechDictation(
    private val activity: Activity,
    private val requestAudioPermission: () -> Unit,
    private val onPartialResult: (String) -> Unit = {},
    internal val recognizerFactory: ((Boolean) -> RecognizerHandle?)? = null,
    internal val isOnDeviceAvailable: () -> Boolean = {
        Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            SpeechRecognizer.isOnDeviceRecognitionAvailable(activity)
    },
    internal val isNetworkOnline: () -> Boolean = { isDeviceNetworkOnline(activity) },
) {
    interface RecognizerHandle {
        fun setRecognitionListener(listener: RecognitionListener)
        fun startListening(intent: Intent)
        fun stopListening()
        fun cancel()
        fun destroy()
    }

    private class PlatformRecognizerHandle(
        private val delegate: SpeechRecognizer,
    ) : RecognizerHandle {
        override fun setRecognitionListener(listener: RecognitionListener) =
            delegate.setRecognitionListener(listener)

        override fun startListening(intent: Intent) = delegate.startListening(intent)
        override fun stopListening() = delegate.stopListening()
        override fun cancel() = delegate.cancel()
        override fun destroy() = delegate.destroy()
    }

    internal companion object {
        const val STOP_FALLBACK_WITH_PARTIAL_MS = 220L
        const val STOP_FALLBACK_EMPTY_MS = 900L

        internal fun isDeviceNetworkOnline(context: Context): Boolean =
            runCatching {
                val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE)
                    as? ConnectivityManager ?: return true
                val active = cm.activeNetwork ?: return false
                val caps = cm.getNetworkCapabilities(active) ?: return false
                caps.hasCapability(NetworkCapabilities.NET_CAPABILITY_INTERNET)
            }.getOrDefault(true)

        internal fun isRetryableNetworkError(error: Int): Boolean =
            error == SpeechRecognizer.ERROR_NETWORK ||
                error == SpeechRecognizer.ERROR_NETWORK_TIMEOUT ||
                error == SpeechRecognizer.ERROR_SERVER ||
                (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    error == SpeechRecognizer.ERROR_SERVER_DISCONNECTED)
    }

    private val mainHandler = Handler(Looper.getMainLooper())
    private var recognizer: RecognizerHandle? = null
    private var pendingResult: MethodChannel.Result? = null
    private var waitingForPermission = false
    private var stopRequested = false
    private var triedOnDeviceFallback = false
    private var lastPartialText = ""
    private var fallbackPrefixText = ""
    private var activeLocaleTag: String? = null
    private var sessionGeneration: Long = 0L
    private var destroyed = false

    fun start(result: MethodChannel.Result, localeTag: String? = null) {
        mainHandler.post {
            if (destroyed || activity.isDestroyed) {
                result.success("__bistre_status:cancelled")
                return@post
            }
            sessionGeneration++
            finishPending("__bistre_status:cancelled")
            pendingResult = result
            stopRequested = false
            triedOnDeviceFallback = false
            lastPartialText = ""
            fallbackPrefixText = ""
            activeLocaleTag = localeTag?.trim()?.ifEmpty { null }

            val hasMic = ContextCompat.checkSelfPermission(
                activity,
                Manifest.permission.RECORD_AUDIO,
            ) == PackageManager.PERMISSION_GRANTED
            if (!hasMic) {
                waitingForPermission = true
                requestAudioPermission()
                return@post
            }
            startSessionListening(myGen = sessionGeneration)
        }
    }

    fun onPermissionResult(granted: Boolean) {
        mainHandler.post {
            if (destroyed || activity.isDestroyed || !waitingForPermission) return@post
            waitingForPermission = false
            if (!granted) {
                finishPending("__bistre_status:mic_unavailable")
                return@post
            }
            startSessionListening(myGen = sessionGeneration)
        }
    }

    private fun startSessionListening(myGen: Long) {
        val offline = !isNetworkOnline()
        val startOnDevice = offline && isOnDeviceAvailable()
        if (startOnDevice) {
            triedOnDeviceFallback = true
        }
        beginListening(
            useOnDevice = startOnDevice,
            preferOffline = startOnDevice || offline,
            myGen = myGen,
        )
    }

    private fun combineWithPrefix(text: String): String {
        val clean = text.trim()
        val prefix = fallbackPrefixText
        if (prefix.isEmpty()) return clean
        if (clean.isEmpty()) return prefix
        return "$prefix $clean"
    }

    fun stop() {
        mainHandler.post {
            if (destroyed) return@post
            if (waitingForPermission) {
                waitingForPermission = false
                sessionGeneration++
                finishPending("__bistre_status:cancelled")
                return@post
            }
            val active = recognizer ?: run {
                finishPending(lastPartialText.ifBlank { "__bistre_status:cancelled" })
                return@post
            }
            stopRequested = true
            val stopGen = sessionGeneration
            runCatching { active.stopListening() }.onFailure {
                destroyRecognizer()
                finishPending(lastPartialText.ifBlank { "__bistre_status:cancelled" })
                return@post
            }
            // Safety fallback if the recognizer does not emit onResults/onError after stopListening.
            val delayMs = if (lastPartialText.isNotBlank()) {
                STOP_FALLBACK_WITH_PARTIAL_MS
            } else {
                STOP_FALLBACK_EMPTY_MS
            }
            scheduleStopFallback(stopGen, delayMs)
        }
    }

    private fun scheduleStopFallback(stopGen: Long, delayMs: Long) {
        mainHandler.postDelayed({
            if (!destroyed && stopGen == sessionGeneration && stopRequested && pendingResult != null) {
                destroyRecognizer()
                finishPending(lastPartialText.ifBlank { "__bistre_status:cancelled" })
            }
        }, delayMs)
    }

    fun destroy() {
        destroyed = true
        sessionGeneration++
        mainHandler.removeCallbacksAndMessages(null)
        waitingForPermission = false
        stopRequested = false
        destroyRecognizer()
        finishPending(null)
    }

    internal fun resolvedLanguageTag(): String {
        val tag = activeLocaleTag
        if (!tag.isNullOrBlank()) {
            val locale = Locale.forLanguageTag(tag)
            if (locale.language.isNotEmpty()) return locale.toLanguageTag()
        }
        return Locale.getDefault().toLanguageTag()
    }

    private fun beginListening(useOnDevice: Boolean, preferOffline: Boolean, myGen: Long) {
        if (destroyed || activity.isDestroyed || myGen != sessionGeneration) return
        destroyRecognizer()
        val sr = createRecognizer(useOnDevice)
        if (sr == null) {
            finishPending("__bistre_status:mic_unavailable")
            return
        }
        recognizer = sr
        sr.setRecognitionListener(object : RecognitionListener {
            override fun onReadyForSpeech(params: Bundle?) {}
            override fun onBeginningOfSpeech() {}
            override fun onRmsChanged(rmsdB: Float) {}
            override fun onBufferReceived(buffer: ByteArray?) {}
            override fun onEndOfSpeech() {}
            override fun onEvent(eventType: Int, params: Bundle?) {}

            override fun onPartialResults(partialResults: Bundle?) {
                if (destroyed || myGen != sessionGeneration) return
                val rawPartial = partialResults
                    ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    ?.firstOrNull()
                    ?.trim()
                    .orEmpty()
                val partial = combineWithPrefix(rawPartial)
                if (partial.isNotEmpty() && partial != lastPartialText) {
                    val hadPartial = lastPartialText.isNotBlank()
                    lastPartialText = partial
                    onPartialResult(partial)
                    if (stopRequested && !hadPartial) {
                        scheduleStopFallback(myGen, STOP_FALLBACK_WITH_PARTIAL_MS)
                    }
                }
            }

            override fun onResults(results: Bundle?) {
                if (destroyed || myGen != sessionGeneration) return
                val rawSpoken = results
                    ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    ?.firstOrNull()
                    ?.trim()
                    .orEmpty()
                val spoken = if (rawSpoken.isNotEmpty()) {
                    combineWithPrefix(rawSpoken)
                } else {
                    lastPartialText
                }
                destroyRecognizer()
                finishPending(spoken.ifEmpty { "__bistre_status:no_speech" })
            }

            override fun onError(error: Int) {
                if (destroyed || myGen != sessionGeneration) return
                val partial = lastPartialText.trim()
                if (stopRequested && partial.isNotEmpty()) {
                    destroyRecognizer()
                    finishPending(partial)
                    return
                }
                val canRetryOnDevice = !useOnDevice &&
                    !stopRequested &&
                    !triedOnDeviceFallback &&
                    isOnDeviceAvailable() &&
                    isRetryableNetworkError(error)
                if (canRetryOnDevice) {
                    triedOnDeviceFallback = true
                    if (partial.isNotEmpty()) {
                        fallbackPrefixText = partial
                    }
                    beginListening(useOnDevice = true, preferOffline = true, myGen = myGen)
                    return
                }
                destroyRecognizer()
                val status = when {
                    partial.isNotEmpty() -> partial
                    stopRequested -> "__bistre_status:cancelled"
                    error == SpeechRecognizer.ERROR_AUDIO ||
                        error == SpeechRecognizer.ERROR_INSUFFICIENT_PERMISSIONS ||
                        error == SpeechRecognizer.ERROR_RECOGNIZER_BUSY ||
                        error == SpeechRecognizer.ERROR_CLIENT -> "__bistre_status:mic_unavailable"
                    else -> "__bistre_status:no_speech"
                }
                finishPending(status)
            }
        })

        val languageTag = resolvedLanguageTag()
        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
            )
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, languageTag)
            putExtra(RecognizerIntent.EXTRA_LANGUAGE_PREFERENCE, languageTag)
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, activity.packageName)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
            if (preferOffline) {
                putExtra(RecognizerIntent.EXTRA_PREFER_OFFLINE, true)
            }
        }
        runCatching { sr.startListening(intent) }.onFailure {
            destroyRecognizer()
            finishPending("__bistre_status:mic_unavailable")
        }
    }

    private fun createRecognizer(useOnDevice: Boolean): RecognizerHandle? {
        recognizerFactory?.let { return it(useOnDevice) }
        if (useOnDevice) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && isOnDeviceAvailable()) {
                return runCatching {
                    SpeechRecognizer.createOnDeviceSpeechRecognizer(activity)
                }.getOrNull()?.let(::PlatformRecognizerHandle)
            }
            return null
        }
        if (SpeechRecognizer.isRecognitionAvailable(activity)) {
            return runCatching {
                SpeechRecognizer.createSpeechRecognizer(activity)
            }.getOrNull()?.let(::PlatformRecognizerHandle)
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S && isOnDeviceAvailable()) {
            triedOnDeviceFallback = true
            return runCatching {
                SpeechRecognizer.createOnDeviceSpeechRecognizer(activity)
            }.getOrNull()?.let(::PlatformRecognizerHandle)
        }
        return null
    }

    private fun destroyRecognizer() {
        val active = recognizer ?: return
        recognizer = null
        runCatching { active.cancel() }
        runCatching { active.destroy() }
    }

    private fun finishPending(value: String?) {
        val cb = pendingResult ?: return
        pendingResult = null
        stopRequested = false
        lastPartialText = ""
        fallbackPrefixText = ""
        cb.success(value)
    }
}
