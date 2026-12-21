package dev.bistre.bistre_app

import android.Manifest
import android.annotation.SuppressLint
import android.app.Activity
import android.content.pm.PackageManager
import android.media.AudioFormat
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
 */
class AndroidMicCapture(
    private val activity: Activity,
    private val requestAudioPermission: () -> Unit,
    private val onPcmChunk: (String) -> Unit,
) {
    private val mainHandler = Handler(Looper.getMainLooper())
    private val active = AtomicBoolean(false)
    private val destroyed = AtomicBoolean(false)
    private val generation = AtomicLong(0L)
    private var pendingStartResult: MethodChannel.Result? = null
    private var audioRecord: AudioRecord? = null
    private var captureThread: Thread? = null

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
            pendingStartResult?.success(false)
            pendingStartResult = result
            requestAudioPermission()
            return
        }
        result.success(startCaptureInternal())
    }

    fun onPermissionResult(granted: Boolean) {
        val cb = pendingStartResult ?: return
        pendingStartResult = null
        if (!granted || destroyed.get()) {
            cb.success(false)
            return
        }
        cb.success(startCaptureInternal())
    }

    fun stop() {
        generation.incrementAndGet()
        active.set(false)
        pendingStartResult?.success(false)
        pendingStartResult = null
        val rec = audioRecord
        audioRecord = null
        val thread = captureThread
        captureThread = null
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
    private fun startCaptureInternal(): Boolean {
        stop()
        if (destroyed.get()) return false
        val hasMic = ContextCompat.checkSelfPermission(
            activity,
            Manifest.permission.RECORD_AUDIO,
        ) == PackageManager.PERMISSION_GRANTED
        if (!hasMic) return false

        val minBuf = AudioRecord.getMinBufferSize(
            SAMPLE_RATE_HZ,
            AudioFormat.CHANNEL_IN_MONO,
            AudioFormat.ENCODING_PCM_16BIT,
        )
        if (minBuf <= 0) return false
        val bufferBytes = minBuf.coerceIn(CHUNK_BYTES, MAX_BUFFER_BYTES)
        val recorder = try {
            AudioRecord(
                MediaRecorder.AudioSource.VOICE_COMMUNICATION,
                SAMPLE_RATE_HZ,
                AudioFormat.CHANNEL_IN_MONO,
                AudioFormat.ENCODING_PCM_16BIT,
                bufferBytes,
            )
        } catch (err: Throwable) {
            Log.w("Bistre", "AudioRecord creation failed: ${err.message}")
            return false
        }
        if (recorder.state != AudioRecord.STATE_INITIALIZED) {
            runCatching { recorder.release() }
            return false
        }
        try {
            recorder.startRecording()
        } catch (err: Throwable) {
            Log.w("Bistre", "AudioRecord start failed: ${err.message}")
            runCatching { recorder.release() }
            return false
        }

        val myGen = generation.incrementAndGet()
        audioRecord = recorder
        active.set(true)
        val thread = Thread({
            val buf = ByteArray(CHUNK_BYTES)
            while (active.get() && !destroyed.get() && generation.get() == myGen) {
                val read = try {
                    recorder.read(buf, 0, buf.size)
                } catch (_: Throwable) {
                    break
                }
                if (read <= 0) {
                    if (read < 0) break
                    continue
                }
                val chunk = if (read == buf.size) buf.copyOf() else buf.copyOfRange(0, read)
                val b64 = Base64.encodeToString(chunk, Base64.NO_WRAP)
                mainHandler.post {
                    if (active.get() && !destroyed.get() && generation.get() == myGen) {
                        onPcmChunk(b64)
                    }
                }
            }
        }, "bistre-android-mic").apply { isDaemon = true }
        captureThread = thread
        thread.start()
        return true
    }

    internal fun attachActiveForTest(rec: AudioRecord, thread: Thread) {
        audioRecord = rec
        captureThread = thread
        active.set(true)
    }

    companion object {
        const val SAMPLE_RATE_HZ = 16_000

        /** 100 ms of 16 kHz 16-bit mono PCM (`16000 * 2 * 0.1 = 3200` bytes). */
        const val CHUNK_BYTES = 3_200
        const val MAX_BUFFER_BYTES = 32_768
        const val STOP_JOIN_TIMEOUT_MS = 500L
    }
}
