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
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Coordinates Android audio focus (`AudioFocusRequest`) and output-device disconnect broadcasts
 * (`AudioManager.ACTION_AUDIO_BECOMING_NOISY`) across concurrent playback, TTS, and microphone
 * capture owners via explicit [FocusLease] handles.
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

    class FocusLease internal constructor(
        private val releaseAction: () -> Unit,
    ) {
        private val released = AtomicBoolean(false)

        fun release() {
            if (released.compareAndSet(false, true)) {
                releaseAction()
            }
        }
    }

    private data class LeaseEntry(
        val listenForBecomingNoisy: Boolean,
        val onLoss: (LossReason) -> Unit,
    )

    private val lock = Any()
    private var active = false
    private var activeRequest: AudioFocusRequest? = null
    private var nextLeaseId = 1L
    private val activeLeases = LinkedHashMap<Long, LeaseEntry>()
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

    internal val activeLeaseCountForTest: Int
        get() = synchronized(lock) { activeLeases.size }

    fun acquireFocus(
        attributes: AudioAttributes,
        focusGain: Int = AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
        listenForBecomingNoisy: Boolean = true,
        onLoss: (LossReason) -> Unit,
    ): FocusLease? {
        synchronized(lock) {
            if (!active) {
                if (!requestOsFocusLocked(attributes, focusGain)) {
                    return null
                }
                active = true
            }
            val leaseId = nextLeaseId++
            activeLeases[leaseId] = LeaseEntry(
                listenForBecomingNoisy = listenForBecomingNoisy,
                onLoss = onLoss,
            )
            if (listenForBecomingNoisy && !noisyReceiverRegistered) {
                registerNoisyReceiverLocked()
            }
            return FocusLease { releaseLease(leaseId) }
        }
    }

    fun destroy() {
        synchronized(lock) {
            activeLeases.clear()
            unregisterNoisyReceiverLocked()
            if (active) {
                active = false
                abandonOsFocusLocked()
            }
        }
    }

    internal fun simulateBecomingNoisyForTest() {
        dispatchLoss(LossReason.BECOMING_NOISY)
    }

    internal fun simulateFocusChangeForTest(focusChange: Int) {
        focusChangeListener.onAudioFocusChange(focusChange)
    }

    private fun releaseLease(leaseId: Long) {
        synchronized(lock) {
            if (activeLeases.remove(leaseId) == null) return
            if (activeLeases.isEmpty()) {
                unregisterNoisyReceiverLocked()
                if (active) {
                    active = false
                    abandonOsFocusLocked()
                }
            } else if (activeLeases.values.none { it.listenForBecomingNoisy }) {
                unregisterNoisyReceiverLocked()
            }
        }
    }

    private fun dispatchLoss(reason: LossReason) {
        val callbacks = synchronized(lock) {
            if (!active && activeLeases.isEmpty()) return
            val snapshot = activeLeases.values.map { it.onLoss }
            activeLeases.clear()
            unregisterNoisyReceiverLocked()
            if (active) {
                active = false
                abandonOsFocusLocked()
            }
            snapshot
        }
        if (callbacks.isEmpty()) return
        if (Looper.myLooper() == mainHandler.looper) {
            for (cb in callbacks) {
                cb(reason)
            }
        } else {
            mainHandler.post {
                for (cb in callbacks) {
                    cb(reason)
                }
            }
        }
    }

    private fun requestOsFocusLocked(attributes: AudioAttributes, focusGain: Int): Boolean {
        val customBackend = backend
        if (customBackend != null) {
            return customBackend.requestFocus(attributes, focusGain, focusChangeListener)
        }
        val am = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager ?: return true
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
            activeRequest = request
            return true
        }
        return false
    }

    private fun abandonOsFocusLocked() {
        val reqToAbandon = activeRequest
        activeRequest = null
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

    private fun registerNoisyReceiverLocked() {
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

    private fun unregisterNoisyReceiverLocked() {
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
