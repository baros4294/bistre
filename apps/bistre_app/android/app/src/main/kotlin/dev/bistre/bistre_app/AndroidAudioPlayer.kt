package dev.bistre.bistre_app

import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaPlayer
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Generation-guarded Android audio playback controller for `playWavBytes` and `playMediaFile`
 * (`3B D3-3`, `3C P1-2`).
 *
 * Every new playback request, stop call, focus loss, headset unplug, or activity destruction
 * increments [generation] so in-flight background writes and asynchronous `MediaPlayer`
 * completions release resources, abandon audio focus, and delete temp WAV files cleanly.
 */
class AndroidAudioPlayer(
    private val cacheDirProvider: () -> File,
    private val ioExecutor: Executor,
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
    private val onPlaybackFailed: () -> Unit,
    private val playerFactory: () -> PlayerHandle = { RealMediaPlayerHandle() },
    private val audioFocusController: AndroidAudioFocusController? = null,
) {
    interface PlayerHandle {
        fun setDataSource(path: String)
        fun setOnPreparedListener(listener: () -> Unit)
        fun setOnCompletionListener(listener: () -> Unit)
        fun setOnErrorListener(listener: (what: Int, extra: Int) -> Unit)
        fun prepareAsync()
        fun start()
        fun release()
    }

    private class RealMediaPlayerHandle : PlayerHandle {
        private val inner = MediaPlayer().apply {
            setAudioAttributes(speechAudioAttributes())
        }
        override fun setDataSource(path: String) = inner.setDataSource(path)
        override fun setOnPreparedListener(listener: () -> Unit) {
            inner.setOnPreparedListener { listener() }
        }
        override fun setOnCompletionListener(listener: () -> Unit) {
            inner.setOnCompletionListener { listener() }
        }
        override fun setOnErrorListener(listener: (what: Int, extra: Int) -> Unit) {
            inner.setOnErrorListener { _, what, extra ->
                listener(what, extra)
                true
            }
        }
        override fun prepareAsync() = inner.prepareAsync()
        override fun start() = inner.start()
        override fun release() = inner.release()
    }

    private val generation = AtomicLong(0L)
    private val destroyed = AtomicBoolean(false)
    private val queuedWavChunks = ArrayDeque<ByteArray>()
    private var wavPipelineBusy = false
    private var activePlayer: PlayerHandle? = null
    private var currentTempWav: File? = null
    private var pendingWavResult: MethodChannel.Result? = null

    internal fun currentGeneration(): Long = generation.get()
    internal fun isDestroyed(): Boolean = destroyed.get()

    fun playWavBytes(
        bytes: ByteArray,
        waitForCompletion: Boolean,
        result: MethodChannel.Result,
    ) {
        if (bytes.isEmpty() || destroyed.get()) {
            result.success(false)
            return
        }
        if (!waitForCompletion && (wavPipelineBusy || activePlayer != null)) {
            if (queuedWavChunks.size >= MAX_QUEUED_WAV_CHUNKS) {
                queuedWavChunks.removeFirst()
            }
            queuedWavChunks.addLast(bytes.copyOf())
            result.success(true)
            return
        }
        queuedWavChunks.clear()
        val myGen = generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = true, abandonFocus = false)
        if (!acquirePlaybackFocus(myGen)) {
            audioFocusController?.abandonFocus()
            if (waitForCompletion) {
                result.error(
                    "android_audio_focus_denied",
                    "Audio playback failed: System denied audio focus. Pause other audio apps and retry.",
                    null,
                )
            } else {
                result.success(false)
            }
            return
        }
        if (waitForCompletion) {
            pendingWavResult = result
        } else {
            result.success(true)
        }
        startWavChunk(bytes.copyOf(), myGen)
    }

    private fun acquirePlaybackFocus(myGen: Long): Boolean {
        val controller = audioFocusController ?: return true
        return controller.requestFocus(
            attributes = speechAudioAttributes(),
            focusGain = AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
            listenForBecomingNoisy = true,
            onLoss = { reason -> handleFocusOrRouteLoss(myGen, reason) },
        )
    }

    private fun handleFocusOrRouteLoss(myGen: Long, reason: AndroidAudioFocusController.LossReason) {
        if (destroyed.get() || generation.get() != myGen) return
        queuedWavChunks.clear()
        wavPipelineBusy = false
        generation.incrementAndGet()
        val (code, message) = when (reason) {
            AndroidAudioFocusController.LossReason.BECOMING_NOISY ->
                "android_audio_becoming_noisy" to
                    "Audio playback stopped: Headphones or Bluetooth output disconnected. Reconnect audio output and retry."
            AndroidAudioFocusController.LossReason.PERMANENT_LOSS,
            AndroidAudioFocusController.LossReason.TRANSIENT_LOSS,
            -> "android_audio_focus_lost" to
                "Audio playback stopped: Another app took audio focus. Resume playback when audio is available."
        }
        Log.w("Bistre", message)
        releasePlayerInternal(completePendingWith = null, abandonFocus = true)
        onPlaybackFailed()
        completePendingWavError(code, message)
    }

    private fun startWavChunk(bytes: ByteArray, myGen: Long) {
        wavPipelineBusy = true
        val cache = cacheDirProvider()
        ioExecutor.execute {
            if (destroyed.get() || generation.get() != myGen) {
                mainHandler.post {
                    if (generation.get() == myGen) {
                        wavPipelineBusy = false
                        completePendingWav(true)
                    }
                }
                return@execute
            }
            val tmp = runCatching {
                File.createTempFile("bistre_audio_", detectAudioExtension(bytes), cache).apply {
                    writeBytes(bytes)
                }
            }.getOrNull()
            if (tmp == null) {
                mainHandler.post {
                    if (generation.get() == myGen) {
                        wavPipelineBusy = false
                        audioFocusController?.abandonFocus()
                        completePendingWavError(
                            "android_audio_temp_write_failed",
                            "Audio playback failed: Could not write temporary audio file to app cache. Free storage space and retry.",
                        )
                        drainNextQueuedWav(myGen)
                    }
                }
                return@execute
            }
            if (destroyed.get() || generation.get() != myGen) {
                runCatching { tmp.delete() }
                mainHandler.post {
                    if (generation.get() == myGen) {
                        wavPipelineBusy = false
                        completePendingWav(true)
                    }
                }
                return@execute
            }
            mainHandler.post {
                if (destroyed.get() || generation.get() != myGen) {
                    runCatching { tmp.delete() }
                    return@post
                }
                releasePlayerInternal(completePendingWith = null, abandonFocus = false)
                currentTempWav = tmp
                val player = playerFactory()
                runCatching {
                    activePlayer = player
                    player.setDataSource(tmp.absolutePath)
                    player.setOnPreparedListener {
                        if (destroyed.get() || generation.get() != myGen) {
                            releaseSpecificPlayer(player, tmp)
                            return@setOnPreparedListener
                        }
                        player.start()
                    }
                    player.setOnCompletionListener {
                        releaseSpecificPlayer(player, tmp)
                        if (generation.get() == myGen) {
                            wavPipelineBusy = false
                            completePendingWav(true)
                            if (queuedWavChunks.isEmpty()) {
                                audioFocusController?.abandonFocus()
                            } else {
                                drainNextQueuedWav(myGen)
                            }
                        }
                    }
                    player.setOnErrorListener { what, extra ->
                        Log.w("Bistre", "MediaPlayer wav error: what=$what extra=$extra")
                        releaseSpecificPlayer(player, tmp)
                        if (!destroyed.get() && generation.get() == myGen) {
                            wavPipelineBusy = false
                            onPlaybackFailed()
                            completePendingWavError(
                                "android_media_player_error",
                                "Audio playback failed: MediaPlayer error (what=$what, extra=$extra). Retry playback or verify the audio format.",
                            )
                            if (queuedWavChunks.isEmpty()) {
                                audioFocusController?.abandonFocus()
                            } else {
                                drainNextQueuedWav(myGen)
                            }
                        }
                    }
                    player.prepareAsync()
                }.onFailure { err ->
                    Log.w("Bistre", "MediaPlayer wav prepare failed: ${err.message}")
                    releaseSpecificPlayer(player, tmp)
                    if (generation.get() == myGen) {
                        wavPipelineBusy = false
                        completePendingWavError(
                            "android_media_player_prepare_failed",
                            "Audio playback failed: MediaPlayer prepare threw ${err.javaClass.simpleName}: ${err.message}. Verify the audio file and retry.",
                        )
                        if (queuedWavChunks.isEmpty()) {
                            audioFocusController?.abandonFocus()
                        } else {
                            drainNextQueuedWav(myGen)
                        }
                    }
                }
            }
        }
    }

    private fun drainNextQueuedWav(myGen: Long) {
        if (destroyed.get() || generation.get() != myGen) return
        val next = queuedWavChunks.removeFirstOrNull() ?: return
        startWavChunk(next, myGen)
    }

    fun playSound(path: String): Boolean {
        if (destroyed.get()) return false
        queuedWavChunks.clear()
        wavPipelineBusy = false
        val myGen = generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = true, abandonFocus = false)
        if (!acquirePlaybackFocus(myGen)) {
            audioFocusController?.abandonFocus()
            return false
        }
        val player = playerFactory()
        return runCatching {
            activePlayer = player
            player.setDataSource(path)
            player.setOnPreparedListener {
                if (destroyed.get() || generation.get() != myGen) {
                    releaseSpecificPlayer(player, null)
                    return@setOnPreparedListener
                }
                player.start()
            }
            player.setOnCompletionListener {
                releaseSpecificPlayer(player, null)
                if (generation.get() == myGen) {
                    audioFocusController?.abandonFocus()
                }
            }
            player.setOnErrorListener { what, extra ->
                Log.w("Bistre", "MediaPlayer sound error: what=$what extra=$extra")
                releaseSpecificPlayer(player, null)
                if (!destroyed.get() && generation.get() == myGen) {
                    audioFocusController?.abandonFocus()
                    onPlaybackFailed()
                }
            }
            player.prepareAsync()
        }.onFailure {
            releaseSpecificPlayer(player, null)
            audioFocusController?.abandonFocus()
            Log.w("Bistre", "Audio playback failed: Could not start '$path' (${it.message}). Check that the file exists.")
        }.isSuccess
    }

    fun stop() {
        queuedWavChunks.clear()
        wavPipelineBusy = false
        generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = true, abandonFocus = true)
    }

    fun destroy() {
        destroyed.set(true)
        queuedWavChunks.clear()
        wavPipelineBusy = false
        generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = false, abandonFocus = true)
    }

    private fun releaseSpecificPlayer(player: PlayerHandle, tmp: File?) {
        runCatching { player.release() }
        if (activePlayer === player) activePlayer = null
        if (tmp != null) {
            if (currentTempWav === tmp) currentTempWav = null
            runCatching { tmp.delete() }
        }
    }

    private fun releasePlayerInternal(completePendingWith: Boolean?, abandonFocus: Boolean) {
        if (completePendingWith != null) {
            completePendingWav(completePendingWith)
        }
        val active = activePlayer
        activePlayer = null
        runCatching { active?.release() }
        val tmp = currentTempWav
        currentTempWav = null
        runCatching { tmp?.delete() }
        if (abandonFocus) {
            audioFocusController?.abandonFocus()
        }
    }

    private fun completePendingWav(ok: Boolean) {
        val cb = pendingWavResult ?: return
        pendingWavResult = null
        cb.success(ok)
    }

    private fun completePendingWavError(code: String, message: String) {
        val cb = pendingWavResult ?: return
        pendingWavResult = null
        cb.error(code, message, null)
    }

    companion object {
        private const val MAX_QUEUED_WAV_CHUNKS = 64

        internal fun speechAudioAttributes(): AudioAttributes =
            AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_SPEECH)
                .build()

        internal fun detectAudioExtension(bytes: ByteArray): String {
            if (bytes.size >= 4) {
                val b0 = bytes[0].toInt() and 0xFF
                val b1 = bytes[1].toInt() and 0xFF
                val b2 = bytes[2].toInt() and 0xFF
                val b3 = bytes[3].toInt() and 0xFF
                if (b0 == 'R'.code && b1 == 'I'.code && b2 == 'F'.code && b3 == 'F'.code) {
                    return ".wav"
                }
                if (b0 == 'O'.code && b1 == 'g'.code && b2 == 'g'.code && b3 == 'S'.code) {
                    return ".ogg"
                }
                if (b0 == 'f'.code && b1 == 'L'.code && b2 == 'a'.code && b3 == 'C'.code) {
                    return ".flac"
                }
                if (b0 == 'I'.code && b1 == 'D'.code && b2 == '3'.code) {
                    return ".mp3"
                }
                if (b0 == 0xFF && (b1 and 0xE0) == 0xE0) {
                    return ".mp3"
                }
            }
            if (bytes.size >= 8 &&
                bytes[4] == 'f'.code.toByte() &&
                bytes[5] == 't'.code.toByte() &&
                bytes[6] == 'y'.code.toByte() &&
                bytes[7] == 'p'.code.toByte()
            ) {
                return ".m4a"
            }
            return ".wav"
        }
    }
}
