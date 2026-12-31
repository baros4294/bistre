package dev.bistre.bistre_app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.pm.PackageManager
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioRecord
import android.media.MediaRecorder
import android.os.Handler
import android.os.Looper
import android.util.Base64
import android.util.Log
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Bounded Android `AudioRecord` microphone stream (`3B D3-3`): captures 16 kHz 16-bit mono PCM
 * chunks and delivers base64 frames over `bistre/desktop_host` (`onMicPcmChunk`).
 *
 * Serializes concurrent start/stop/destroy transitions, coordinates audio focus and headset
 * disconnect handling, and reports structured `<Failure>: <Cause>. <Fix>` errors on permission,
 * hardware, or stream failures.
 */
class AndroidMicCapture(
    private val activity: Activity,
    private val requestAudioPermission: () -> Unit,
    private val onPcmChunk: (String) -> Unit,
    private val audioFocusController: AndroidAudioFocusController? = null,
    private val onCaptureError: ((code: String, message: String) -> Unit)? = null,
    private val recorderFactory: ((source: Int, bufferBytes: Int) -> RecorderHandle?)? = null,
    private val minBufferSizeProvider: () -> Int = {
        AudioRecord.getMinBufferSize(
            SAMPLE_RATE_HZ,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
    },
) {
    interface RecorderHandle {
        val isInitialized: Boolean
        fun startRecording()
        fun read(buffer: ByteArray, offset: Int, size: Int): Int
        fun stop()
        fun release()
    }

    private class RealRecorderHandle(
        private val inner: AudioRecord,
    ) : RecorderHandle {
        override val isInitialized: Boolean
            get() = inner.state == AudioRecord.STATE_INITIALIZED
        override fun startRecording() = inner.startRecording()
        override fun read(buffer: ByteArray, offset: Int, size: Int): Int = inner.read(buffer, offset, size)
        override fun stop() = inner.stop()
        override fun release() = inner.release()
    }

    private val stateLock = Any()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val active = AtomicBoolean(false)
    private val destroyed = AtomicBoolean(false)
    private val generation = AtomicLong(0L)
    private var pendingStartResult: MethodChannel.Result? = null
    private var audioRecord: RecorderHandle? = null
    private var captureThread: Thread? = null
    private var focusLease: AndroidAudioFocusController.FocusLease? = null

    @Volatile
    internal var lastErrorMessage: String? = null
        private set

    fun start(result: MethodChannel.Result) {
        if (destroyed.get()) {
            result.success(false)
            return
        }
        val hasMic = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasMic) {
            val superseded = synchronized(stateLock) {
                val prev = pendingStartResult
                pendingStartResult = result
                prev
            }
            superseded?.success(false)
            requestAudioPermission()
            return
        }
        startCaptureInternal(result)
    }

    fun onPermissionResult(granted: Boolean) {
        val cb = synchronized(stateLock) {
            val prev = pendingStartResult
            pendingStartResult = null
            prev
        } ?: return
        if (!granted || destroyed.get()) {
            if (!granted) {
                reportError(
                    "android_mic_permission_denied",
                    "Microphone capture failed: RECORD_AUDIO permission was denied. " +
                        "Enable microphone access in Android App Settings and retry.",
                )
            }
            cb.success(false)
            return
        }
        startCaptureInternal(cb)
    }

    fun stop() {
        val rec: RecorderHandle?
        val thread: Thread?
        val pending: MethodChannel.Result?
        val lease: AndroidAudioFocusController.FocusLease?
        synchronized(stateLock) {
            generation.incrementAndGet()
            active.set(false)
            pending = pendingStartResult
            pendingStartResult = null
            rec = audioRecord
            audioRecord = null
            thread = captureThread
            captureThread = null
            lease = focusLease
            focusLease = null
        }
        lease?.release()
        pending?.success(false)
        if (rec != null) {
            runCatching { rec.stop() }
        }
        if (thread != null) {
            thread.interrupt()
            if (Thread.currentThread() !== thread) {
                runCatching { thread.join(STOP_JOIN_TIMEOUT_MS) }
            }
        }
        if (rec != null) {
            runCatching { rec.release() }
        }
    }

    fun destroy() {
        destroyed.set(true)
        stop()
    }

    @SuppressLint("MissingPermission")
    private fun startCaptureInternal(result: MethodChannel.Result) {
        stop()
        if (destroyed.get()) {
            result.success(false)
            return
        }
        val hasMic = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasMic) {
            reportError(
                "android_mic_permission_denied",
                "Microphone capture failed: RECORD_AUDIO permission is missing. " +
                    "Enable microphone access in Android App Settings and retry.",
            )
            result.success(false)
            return
        }

        val minBuf = minBufferSizeProvider()
        if (minBuf <= 0) {
            val msg = "Microphone capture failed: AudioRecord.getMinBufferSize returned $minBuf for 16 kHz mono PCM16. " +
                "Verify device audio hardware supports 16 kHz recording and retry."
            reportError("android_mic_min_buffer_failed", msg)
            result.error("android_mic_min_buffer_failed", msg, null)
            return
        }
        val bufferBytes = computeBufferBytes(minBuf)
        val myGen = generation.incrementAndGet()
        val acquiredLease = if (audioFocusController != null) {
            audioFocusController.acquireFocus(
                attributes = micAudioAttributes(),
                focusGain = AudioManager.AUDIOFOCUS_GAIN_TRANSIENT,
                listenForBecomingNoisy = true,
                onLoss = { reason -> handleFocusOrRouteLoss(myGen, reason) },
            ) ?: run {
                val msg = "Microphone capture failed: System denied audio focus. " +
                    "Close other voice or media apps and retry."
                reportError("android_mic_focus_denied", msg)
                result.error("android_mic_focus_denied", msg, null)
                return
            }
        } else {
            null
        }

        val sources = intArrayOf(
            MediaRecorder.AudioSource.VOICE_COMMUNICATION,
            MediaRecorder.AudioSource.MIC,
        )
        var recorder: RecorderHandle? = null
        var lastError: String? = null
        for (source in sources) {
            val candidate = try {
                if (recorderFactory != null) {
                    recorderFactory.invoke(source, bufferBytes)
                } else {
                    RealRecorderHandle(
                        AudioRecord(
                            source,
                            SAMPLE_RATE_HZ,
                            AudioFormat.CHANNEL_IN_MONO,
                            AudioFormat.ENCODING_PCM_16BIT,
                            bufferBytes,
                        ),
                    )
                }
            } catch (err: Throwable) {
                lastError = "source=$source: ${err.message}"
                Log.w("Bistre", "AudioRecord creation failed ($lastError)")
                null
            }
            if (candidate != null && candidate.isInitialized) {
                recorder = candidate
                break
            }
            if (candidate != null) {
                lastError = "source=$source: uninitialized"
                runCatching { candidate.release() }
            }
        }
        if (recorder == null) {
            acquiredLease?.release()
            val msg = "Microphone capture failed: AudioRecord failed to initialize (${lastError ?: "unknown"}). " +
                "Close other apps using the microphone and retry."
            reportError("android_mic_init_failed", msg)
            result.error("android_mic_init_failed", msg, null)
            return
        }
        try {
            recorder.startRecording()
        } catch (err: Throwable) {
            runCatching { recorder.release() }
            acquiredLease?.release()
            val msg = "Microphone capture failed: AudioRecord.startRecording threw ${err.javaClass.simpleName}: ${err.message}. " +
                "Grant microphone access and retry."
            reportError("android_mic_start_failed", msg)
            result.error("android_mic_start_failed", msg, null)
            return
        }

        val thread = Thread({
            val buf = ByteArray(CHUNK_BYTES)
            while (active.get() && !destroyed.get() && generation.get() == myGen) {
                val read = try {
                    recorder.read(buf, 0, buf.size)
                } catch (err: Throwable) {
                    if (active.get() && generation.get() == myGen) {
                        handleStreamFailure(
                            myGen,
                            "android_mic_read_error",
                            "Microphone capture stopped: AudioRecord.read threw ${err.javaClass.simpleName}: ${err.message}. " +
                                "Reconnect your microphone and restart capture.",
                        )
                    }
                    break
                }
                if (read < 0) {
                    if (active.get() && generation.get() == myGen) {
                        handleStreamFailure(
                            myGen,
                            "android_mic_read_error",
                            "Microphone capture stopped: AudioRecord.read returned error code $read. " +
                                "Reconnect your microphone and restart capture.",
                        )
                    }
                    break
                }
                if (read == 0) continue
                val chunk = if (read == buf.size) buf.copyOf() else buf.copyOfRange(0, read)
                val b64 = Base64.encodeToString(chunk, Base64.NO_WRAP)
                mainHandler.post {
                    if (active.get() && !destroyed.get() && generation.get() == myGen) {
                        onPcmChunk(b64)
                    }
                }
            }
        }, "bistre-android-mic").apply { isDaemon = true }

        val committed = synchronized(stateLock) {
            if (destroyed.get() || generation.get() != myGen) {
                false
            } else {
                audioRecord = recorder
                captureThread = thread
                focusLease = acquiredLease
                active.set(true)
                true
            }
        }
        if (!committed) {
            runCatching { recorder.stop() }
            runCatching { recorder.release() }
            acquiredLease?.release()
            result.success(false)
            return
        }
        thread.start()
        result.success(true)
    }

    private fun handleFocusOrRouteLoss(myGen: Long, reason: AndroidAudioFocusController.LossReason) {
        if (destroyed.get() || generation.get() != myGen) return
        val (code, message) = when (reason) {
            AndroidAudioFocusController.LossReason.BECOMING_NOISY ->
                "android_mic_becoming_noisy" to
                    "Microphone capture stopped: Headset or Bluetooth audio device disconnected. Reconnect the device and restart capture."
            AndroidAudioFocusController.LossReason.PERMANENT_LOSS,
            AndroidAudioFocusController.LossReason.TRANSIENT_LOSS,
            -> "android_mic_focus_lost" to
                "Microphone capture stopped: Audio focus was taken by another app. Restart capture when the microphone is free."
        }
        reportError(code, message)
        stop()
    }

    private fun handleStreamFailure(myGen: Long, code: String, message: String) {
        if (destroyed.get() || generation.get() != myGen) return
        reportError(code, message)
        mainHandler.post {
            if (generation.get() == myGen) {
                stop()
            }
        }
    }

    private fun reportError(code: String, message: String) {
        lastErrorMessage = message
        Log.w("Bistre", message)
        onCaptureError?.invoke(code, message)
    }

    internal fun attachActiveForTest(rec: AudioRecord, thread: Thread) {
        synchronized(stateLock) {
            audioRecord = RealRecorderHandle(rec)
            captureThread = thread
            active.set(true)
        }
    }

    companion object {
        const val SAMPLE_RATE_HZ = 16_000

        /** 100 ms of 16 kHz 16-bit mono PCM (`16000 * 2 * 0.1 = 3200` bytes). */
        const val CHUNK_BYTES = 3_200
        const val STOP_JOIN_TIMEOUT_MS = 500L

        internal fun micAudioAttributes(): AudioAttributes =
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_VOICE_COMMUNICATION)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()

        /** Ensures buffer is never smaller than the HAL minimum or two 100 ms chunks. */
        internal fun computeBufferBytes(minBufferSize: Int): Int =
            maxOf(minBufferSize, CHUNK_BYTES * 2)
    }
}
