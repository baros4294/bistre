package dev.bistre.bistre_app

import android.content.Context
import android.media.AudioManager
import android.speech.tts.TextToSpeech
import android.speech.tts.UtteranceProgressListener
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.util.Locale

/**
 * Owns Android `TextToSpeech` lazy initialization, locale fallback, utterance tracking,
 * audio focus coordination, and teardown for `speakTextAloud` and `stopAudioPlayback`.
 */
internal class AndroidTtsController(
    private val appContext: Context,
    private val lifecycleCoordinator: AndroidLifecycleCoordinator,
    private val audioFocusController: AndroidAudioFocusController? = null,
) {
    private var pendingTtsResult: MethodChannel.Result? = null
    private var activeUtteranceId: String? = null
    private var pendingInitText: String? = null
    private var pendingInitUtteranceId: String? = null
    private var pendingInitLocaleTag: String? = null
    private var ttsEngine: TextToSpeech? = null
    private var ttsReady: Boolean = false
    private var focusLease: AndroidAudioFocusController.FocusLease? = null

    fun speak(
        text: String,
        localeTag: String?,
        result: MethodChannel.Result,
    ) {
        completePendingTts(true)
        releaseFocusLease()
        pendingTtsResult = result
        val utteranceId = "bistre_tts_${System.nanoTime()}"
        activeUtteranceId = utteranceId
        val trimmed = text.take(MAX_TTS_CHARS)
        if (audioFocusController != null) {
            val lease = audioFocusController.acquireFocus(
                attributes = AndroidAudioPlayer.speechAudioAttributes(),
                focusGain = AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
                listenForBecomingNoisy = true,
                onLoss = {
                    if (activeUtteranceId == utteranceId) {
                        stop()
                    }
                },
            )
            if (lease == null) {
                Log.w(
                    "Bistre",
                    "Text-to-speech failed: System denied audio focus. Pause other audio apps and retry.",
                )
                completePendingTts(false)
                return
            }
            focusLease = lease
        }
        if (ttsEngine == null) {
            pendingInitText = trimmed
            pendingInitUtteranceId = utteranceId
            pendingInitLocaleTag = localeTag
            initializeEngine()
        } else if (ttsReady) {
            speakOnReadyEngine(trimmed, utteranceId, localeTag)
        } else {
            pendingInitText = trimmed
            pendingInitUtteranceId = utteranceId
            pendingInitLocaleTag = localeTag
        }
    }

    fun stop() {
        activeUtteranceId = null
        pendingInitText = null
        pendingInitUtteranceId = null
        pendingInitLocaleTag = null
        runCatching { ttsEngine?.stop() }
        releaseFocusLease()
        completePendingTts(true)
    }

    fun destroy() {
        activeUtteranceId = null
        pendingInitText = null
        pendingInitUtteranceId = null
        pendingInitLocaleTag = null
        completePendingTts(false)
        releaseFocusLease()
        runCatching { ttsEngine?.shutdown() }
        ttsEngine = null
        ttsReady = false
    }

    private fun releaseFocusLease() {
        val lease = focusLease ?: return
        focusLease = null
        lease.release()
    }

    private fun initializeEngine() {
        val engineRef = TextToSpeech(appContext) { status ->
            lifecycleCoordinator.handler.post {
                if (lifecycleCoordinator.isDestroyed) {
                    runCatching { ttsEngine?.shutdown() }
                    ttsEngine = null
                    ttsReady = false
                    pendingTtsResult = null
                    releaseFocusLease()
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
                    if (queuedText != null && queuedId != null && queuedId == activeUtteranceId) {
                        speakOnReadyEngine(queuedText, queuedId, queuedLocale)
                    }
                } else {
                    Log.w(
                        "Bistre",
                        "Text-to-speech initialization failed: Engine returned status $status. " +
                            "Check Android speech synthesis settings and retry.",
                    )
                    ttsReady = false
                    runCatching { ttsEngine?.shutdown() }
                    ttsEngine = null
                    releaseFocusLease()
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
                            releaseFocusLease()
                            completePendingTts(true)
                        }
                    }
                }

                @Deprecated("Deprecated in Java")
                override fun onError(id: String?) {
                    lifecycleCoordinator.postMain {
                        if (id == activeUtteranceId) {
                            releaseFocusLease()
                            completePendingTts(false)
                        }
                    }
                }

                override fun onError(id: String?, errorCode: Int) {
                    lifecycleCoordinator.postMain {
                        if (id == activeUtteranceId) {
                            Log.w(
                                "Bistre",
                                "Text-to-speech playback failed: Utterance error code $errorCode. " +
                                    "Verify installed TTS voice data and retry.",
                            )
                            releaseFocusLease()
                            completePendingTts(false)
                        }
                    }
                }

                override fun onStop(id: String?, interrupted: Boolean) {
                    lifecycleCoordinator.postMain {
                        if (id == activeUtteranceId) {
                            releaseFocusLease()
                            completePendingTts(true)
                        }
                    }
                }
            },
        )
        ttsEngine = engineRef
    }

    private fun speakOnReadyEngine(text: String, utteranceId: String, localeTag: String?) {
        configureTtsLanguage(ttsEngine, localeTag)
        val queued = ttsEngine?.speak(
            text,
            TextToSpeech.QUEUE_FLUSH,
            null,
            utteranceId,
        )
        if (queued != TextToSpeech.SUCCESS) {
            releaseFocusLease()
            completePendingTts(false)
        }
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

    companion object {
        private const val MAX_TTS_CHARS = 3_500
    }
}
