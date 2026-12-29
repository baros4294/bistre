package dev.bistre.bistre_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.media.AudioAttributes
import android.media.AudioFocusRequest
import android.media.AudioManager
import android.os.Handler
import android.os.Looper
import android.util.Log
import androidx.core.content.ContextCompat

/**
 * Coordinates Android audio focus (`AudioFocusRequest`) and output-device disconnect broadcasts
 * (`AudioManager.ACTION_AUDIO_BECOMING_NOISY`) for playback, TTS, and microphone capture.
 * Guarantees receiver unregistration and focus abandonment on stop/teardown.
 */
class AndroidAudioFocusController(
    private val context: Context,
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
    private val backend: FocusBackend? = null,
) {
    enum class LossReason {
        PERMANENT_LOSS,
        TRANSIENT_LOSS,
        BECOMING_NOISY,
    }

    interface FocusBackend {
        fun requestFocus(
            attributes: AudioAttributes,
            focusGain: Int,
            listener: AudioManager.OnAudioFocusChangeListener,
        ): Boolean

        fun abandonFocus()
    }

    private val lock = Any()
    private var active = false
    private var activeRequest: AudioFocusRequest? = null
    private var onLossCallback: ((LossReason) -> Unit)? = null
    private var noisyReceiverRegistered = false

    private val noisyReceiver = object : BroadcastReceiver() {
        override fun onReceive(ctx: Context?, intent: Intent?) {
            if (intent?.action != AudioManager.ACTION_AUDIO_BECOMING_NOISY) return
            dispatchLoss(LossReason.BECOMING_NOISY)
        }
    }

    private val focusChangeListener = AudioManager.OnAudioFocusChangeListener { focusChange ->
        when (focusChange) {
            AudioManager.AUDIOFOCUS_LOSS -> dispatchLoss(LossReason.PERMANENT_LOSS)
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT,
            AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK,
            -> dispatchLoss(LossReason.TRANSIENT_LOSS)
        }
    }

    internal val isFocusActiveForTest: Boolean
        get() = synchronized(lock) { active }

    internal val isNoisyReceiverRegisteredForTest: Boolean
        get() = synchronized(lock) { noisyReceiverRegistered }

    fun requestFocus(
        attributes: AudioAttributes,
        focusGain: Int = AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
        listenForBecomingNoisy: Boolean = true,
        onLoss: (LossReason) -> Unit,
    ): Boolean {
        abandonFocus()
        val granted = if (backend != null) {
            backend.requestFocus(attributes, focusGain, focusChangeListener)
        } else {
            val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            if (am == null) {
                true
            } else {
                val request = AudioFocusRequest.Builder(focusGain)
                    .setAudioAttributes(attributes)
                    .setAcceptsDelayedFocusGain(false)
                    .setOnAudioFocusChangeListener(focusChangeListener, mainHandler)
                    .build()
                val res = try {
                    am.requestAudioFocus(request)
                } catch (err: Throwable) {
                    Log.w(
                        "Bistre",
                        "Audio focus request failed: ${err.javaClass.simpleName}: ${err.message}. " +
                            "Close other audio apps and retry.",
                    )
                    AudioManager.AUDIOFOCUS_REQUEST_FAILED
                }
                if (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED) {
                    synchronized(lock) { activeRequest = request }
                    true
                } else {
                    false
                }
            }
        }
        if (!granted) return false
        synchronized(lock) {
            active = true
            onLossCallback = onLoss
        }
        if (listenForBecomingNoisy) {
            registerNoisyReceiver()
        }
        return true
    }

    fun abandonFocus() {
        val reqToAbandon: AudioFocusRequest?
        synchronized(lock) {
            active = false
            onLossCallback = null
            reqToAbandon = activeRequest
            activeRequest = null
        }
        unregisterNoisyReceiver()
        val customBackend = backend
        if (customBackend != null) {
            runCatching { customBackend.abandonFocus() }
            return
        }
        if (reqToAbandon != null) {
            val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            try {
                am?.abandonAudioFocusRequest(reqToAbandon)
            } catch (err: Throwable) {
                Log.w("Bistre", "Audio focus abandon failed: ${err.javaClass.simpleName}: ${err.message}.")
            }
        }
    }

    fun destroy() {
        abandonFocus()
    }

    internal fun simulateBecomingNoisyForTest() {
        dispatchLoss(LossReason.BECOMING_NOISY)
    }

    internal fun simulateFocusChangeForTest(focusChange: Int) {
        focusChangeListener.onAudioFocusChange(focusChange)
    }

    private fun dispatchLoss(reason: LossReason) {
        val cb = synchronized(lock) {
            if (!active) return
            onLossCallback
        }
        abandonFocus()
        if (cb != null) {
            if (Looper.myLooper() == mainHandler.looper) {
                cb(reason)
            } else {
                mainHandler.post { cb(reason) }
            }
        }
    }

    private fun registerNoisyReceiver() {
        synchronized(lock) {
            if (noisyReceiverRegistered) return
            try {
                ContextCompat.registerReceiver(
                    context.applicationContext,
                    noisyReceiver,
                    IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY),
                    ContextCompat.RECEIVER_NOT_EXPORTED,
                )
                noisyReceiverRegistered = true
            } catch (err: Throwable) {
                Log.w(
                    "Bistre",
                    "Becoming-noisy receiver registration failed: ${err.javaClass.simpleName}: ${err.message}.",
                )
            }
        }
    }

    private fun unregisterNoisyReceiver() {
        synchronized(lock) {
            if (!noisyReceiverRegistered) return
            noisyReceiverRegistered = false
            try {
                context.applicationContext.unregisterReceiver(noisyReceiver)
            } catch (err: Throwable) {
                Log.w(
                    "Bistre",
                    "Becoming-noisy receiver unregister failed: ${err.javaClass.simpleName}: ${err.message}.",
                )
            }
        }
    }
}
