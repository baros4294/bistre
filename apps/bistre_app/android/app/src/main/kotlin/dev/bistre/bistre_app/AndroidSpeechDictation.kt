package dev.bistre.bistre_app

import android.Manifest
import android.app.Activity
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.speech.RecognitionListener
import android.speech.RecognizerIntent
import android.speech.SpeechRecognizer
import androidx.core.app.ActivityCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * Background Android speech-to-text controller backed by `SpeechRecognizer` + `RecognitionListener`.
 * Runs entirely behind Bistre's own composer pill without launching any foreground Google Speech UI.
 */
class AndroidSpeechDictation(
    private val activity: Activity,
    private val requestCode: Int,
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private var recognizer: SpeechRecognizer? = null
    private var pendingResult: MethodChannel.Result? = null
    private var waitingForPermission = false
    private var stopRequested = false
    private var triedOnDeviceFallback = false
    private var lastPartialText = ""

    fun start(result: MethodChannel.Result) {
        mainHandler.post {
            finishPending("__bistre_status:cancelled")
            pendingResult = result
            stopRequested = false
            triedOnDeviceFallback = false
            lastPartialText = ""

            val hasMic = ContextCompat.checkSelfPermission(
                activity,
                Manifest.permission.RECORD_AUDIO,
            ) == PackageManager.PERMISSION_GRANTED
            if (!hasMic) {
                waitingForPermission = true
                ActivityCompat.requestPermissions(
                    activity,
                    arrayOf(Manifest.permission.RECORD_AUDIO),
                    requestCode,
                )
                return@post
            }
            beginListening(useOnDevice = false)
        }
    }

    fun onPermissionResult(granted: Boolean) {
        mainHandler.post {
            if (!waitingForPermission) return@post
            waitingForPermission = false
            if (!granted) {
                finishPending("__bistre_status:mic_unavailable")
                return@post
            }
            beginListening(useOnDevice = false)
        }
    }

    fun stop() {
        mainHandler.post {
            if (waitingForPermission) {
                waitingForPermission = false
                finishPending("__bistre_status:cancelled")
                return@post
            }
            val active = recognizer ?: run {
                finishPending(lastPartialText.ifBlank { "__bistre_status:cancelled" })
                return@post
            }
            stopRequested = true
            runCatching { active.stopListening() }.onFailure {
                destroyRecognizer()
                finishPending(lastPartialText.ifBlank { "__bistre_status:cancelled" })
            }
            // Safety fallback if the recognizer does not emit onResults/onError after stopListening.
            mainHandler.postDelayed({
                if (stopRequested && pendingResult != null) {
                    destroyRecognizer()
                    finishPending(lastPartialText.ifBlank { "__bistre_status:cancelled" })
                }
            }, 900L)
        }
    }

    fun destroy() {
        mainHandler.post {
            waitingForPermission = false
            stopRequested = false
            destroyRecognizer()
            finishPending(null)
        }
    }

    private fun beginListening(useOnDevice: Boolean) {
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
                val partial = partialResults
                    ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    ?.firstOrNull()
                    ?.trim()
                    .orEmpty()
                if (partial.isNotEmpty()) {
                    lastPartialText = partial
                }
            }

            override fun onResults(results: Bundle?) {
                val spoken = results
                    ?.getStringArrayList(SpeechRecognizer.RESULTS_RECOGNITION)
                    ?.firstOrNull()
                    ?.trim()
                    .orEmpty()
                    .ifEmpty { lastPartialText }
                destroyRecognizer()
                finishPending(spoken.ifEmpty { "__bistre_status:no_speech" })
            }

            override fun onError(error: Int) {
                val partial = lastPartialText.trim()
                if (stopRequested && partial.isNotEmpty()) {
                    destroyRecognizer()
                    finishPending(partial)
                    return
                }
                val canRetryOnDevice = !useOnDevice &&
                    !triedOnDeviceFallback &&
                    Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    SpeechRecognizer.isOnDeviceRecognitionAvailable(activity) &&
                    (error == SpeechRecognizer.ERROR_NETWORK ||
                        error == SpeechRecognizer.ERROR_NETWORK_TIMEOUT ||
                        error == SpeechRecognizer.ERROR_SERVER)
                if (canRetryOnDevice) {
                    triedOnDeviceFallback = true
                    beginListening(useOnDevice = true)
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

        val intent = Intent(RecognizerIntent.ACTION_RECOGNIZE_SPEECH).apply {
            putExtra(
                RecognizerIntent.EXTRA_LANGUAGE_MODEL,
                RecognizerIntent.LANGUAGE_MODEL_FREE_FORM,
            )
            putExtra(RecognizerIntent.EXTRA_LANGUAGE, Locale.getDefault().toLanguageTag())
            putExtra(RecognizerIntent.EXTRA_PARTIAL_RESULTS, true)
            putExtra(RecognizerIntent.EXTRA_CALLING_PACKAGE, activity.packageName)
            putExtra(RecognizerIntent.EXTRA_MAX_RESULTS, 1)
        }
        runCatching { sr.startListening(intent) }.onFailure {
            destroyRecognizer()
            finishPending("__bistre_status:mic_unavailable")
        }
    }

    private fun createRecognizer(useOnDevice: Boolean): SpeechRecognizer? {
        if (useOnDevice && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
            if (SpeechRecognizer.isOnDeviceRecognitionAvailable(activity)) {
                return runCatching {
                    SpeechRecognizer.createOnDeviceSpeechRecognizer(activity)
                }.getOrNull()
            }
            return null
        }
        if (SpeechRecognizer.isRecognitionAvailable(activity)) {
            return runCatching {
                SpeechRecognizer.createSpeechRecognizer(activity)
            }.getOrNull()
        }
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
            SpeechRecognizer.isOnDeviceRecognitionAvailable(activity)
        ) {
            triedOnDeviceFallback = true
            return runCatching {
                SpeechRecognizer.createOnDeviceSpeechRecognizer(activity)
            }.getOrNull()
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
        cb.success(value)
    }
}
