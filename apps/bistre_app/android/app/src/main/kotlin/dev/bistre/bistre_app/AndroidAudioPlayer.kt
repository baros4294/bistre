package dev.bistre.bistre_app

import android.media.AudioAttributes
import android.media.AudioManager
import android.media.MediaCodec
import android.media.MediaExtractor
import android.media.MediaFormat
import android.media.MediaPlayer
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.nio.ByteOrder
import java.util.concurrent.Executor
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import kotlin.math.abs
import kotlin.math.max
import kotlin.math.min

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
    private val onPlaybackProgress: ((positionMs: Long, durationMs: Long, isPlaying: Boolean) -> Unit)? = null,
    private val onPlaybackCompleted: (() -> Unit)? = null,
    private val onPlaybackFailedWithDetail: ((String?) -> Unit)? = null,
) {
    interface PlayerHandle {
        fun setDataSource(path: String)
        fun setOnPreparedListener(listener: () -> Unit)
        fun setOnCompletionListener(listener: () -> Unit)
        fun setOnErrorListener(listener: (what: Int, extra: Int) -> Unit)
        fun prepareAsync()
        fun start()
        fun pause() {}
        fun seekTo(msec: Int) {}
        fun duration(): Int = 0
        fun currentPosition(): Int = 0
        fun isPlaying(): Boolean = false
        fun setPlaybackSpeed(speed: Float) {}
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
        override fun pause() = inner.pause()
        override fun seekTo(msec: Int) = inner.seekTo(msec)
        override fun duration(): Int = runCatching { inner.duration }.getOrDefault(0)
        override fun currentPosition(): Int = runCatching { inner.currentPosition }.getOrDefault(0)
        override fun isPlaying(): Boolean = runCatching { inner.isPlaying }.getOrDefault(false)
        override fun setPlaybackSpeed(speed: Float) {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.M) {
                runCatching {
                    val params = inner.playbackParams
                    params.speed = speed
                    inner.playbackParams = params
                }
            }
        }
        override fun release() = inner.release()
    }

    private val generation = AtomicLong(0L)
    private val destroyed = AtomicBoolean(false)
    private val queuedWavChunks = ArrayDeque<ByteArray>()
    private var wavPipelineBusy = false
    private var activePlayer: PlayerHandle? = null
    private var activePrepared = false
    private var activePaused = false
    private var currentPlaybackRate = 1.0f
    private var currentTempWav: File? = null
    private var pendingWavResult: MethodChannel.Result? = null
    private var progressRunnable: Runnable? = null
    private var focusLease: AndroidAudioFocusController.FocusLease? = null

    internal fun currentGeneration(): Long = generation.get()
    internal fun isDestroyed(): Boolean = destroyed.get()

    private fun notifyPlaybackFailed(detail: String?) {
        onPlaybackFailedWithDetail?.invoke(detail) ?: onPlaybackFailed()
    }

    private fun stopProgressPolling() {
        val r = progressRunnable ?: return
        progressRunnable = null
        mainHandler.removeCallbacks(r)
    }

    private fun startProgressPolling(myGen: Long, player: PlayerHandle) {
        stopProgressPolling()
        val poll = object : Runnable {
            override fun run() {
                if (destroyed.get() || generation.get() != myGen || activePlayer !== player) {
                    return
                }
                emitProgress(player, isPlaying = !activePaused && player.isPlaying())
                if (!activePaused) {
                    mainHandler.postDelayed(this, PROGRESS_POLL_INTERVAL_MS)
                }
            }
        }
        progressRunnable = poll
        mainHandler.postDelayed(poll, PROGRESS_POLL_INTERVAL_MS)
    }

    private fun emitProgress(player: PlayerHandle, isPlaying: Boolean) {
        val pos = max(0L, player.currentPosition().toLong())
        val dur = max(0L, player.duration().toLong())
        onPlaybackProgress?.invoke(pos, dur, isPlaying)
    }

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
        releasePlayerInternal(completePendingWith = true, releaseFocus = true)
        if (!acquirePlaybackFocus(myGen)) {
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
        releaseFocusLease()
        val lease = controller.acquireFocus(
            attributes = speechAudioAttributes(),
            focusGain = AudioManager.AUDIOFOCUS_GAIN_TRANSIENT_MAY_DUCK,
            listenForBecomingNoisy = true,
            onLoss = { reason -> handleFocusOrRouteLoss(myGen, reason) },
        ) ?: return false
        focusLease = lease
        return true
    }

    private fun releaseFocusLease() {
        val lease = focusLease ?: return
        focusLease = null
        lease.release()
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
        releasePlayerInternal(completePendingWith = null, releaseFocus = true)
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
                        completePendingWavError(
                            "android_audio_temp_write_failed",
                            "Audio playback failed: Could not write temporary audio file to app cache. Free storage space and retry.",
                        )
                        if (queuedWavChunks.isEmpty()) {
                            releaseFocusLease()
                        } else {
                            drainNextQueuedWav(myGen)
                        }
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
                releasePlayerInternal(completePendingWith = null, releaseFocus = false)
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
                                releaseFocusLease()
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
                                releaseFocusLease()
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
                            releaseFocusLease()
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

    fun playSound(
        path: String,
        startPositionMs: Long = 0L,
        playbackRate: Double = 1.0,
    ): Boolean {
        if (destroyed.get()) return false
        queuedWavChunks.clear()
        wavPipelineBusy = false
        val myGen = generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = true, releaseFocus = true)
        if (!acquirePlaybackFocus(myGen)) {
            return false
        }
        val safeRate = playbackRate.coerceIn(0.25, 4.0).toFloat()
        currentPlaybackRate = safeRate
        activePrepared = false
        activePaused = false
        val player = playerFactory()
        return runCatching {
            activePlayer = player
            player.setDataSource(path)
            player.setOnPreparedListener {
                if (destroyed.get() || generation.get() != myGen) {
                    releaseSpecificPlayer(player, null)
                    return@setOnPreparedListener
                }
                activePrepared = true
                if (startPositionMs > 0L) {
                    runCatching { player.seekTo(startPositionMs.coerceAtMost(Int.MAX_VALUE.toLong()).toInt()) }
                }
                player.start()
                if (safeRate != 1.0f) {
                    player.setPlaybackSpeed(safeRate)
                }
                emitProgress(player, isPlaying = true)
                startProgressPolling(myGen, player)
            }
            player.setOnCompletionListener {
                val dur = max(0L, player.duration().toLong())
                if (generation.get() == myGen) {
                    stopProgressPolling()
                    onPlaybackProgress?.invoke(dur, dur, false)
                    releaseFocusLease()
                    onPlaybackCompleted?.invoke()
                }
                releaseSpecificPlayer(player, null)
            }
            player.setOnErrorListener { what, extra ->
                val detail = "Android MediaPlayer error (what=$what, extra=$extra)."
                Log.w("Bistre", "MediaPlayer sound error: $detail")
                releaseSpecificPlayer(player, null)
                if (!destroyed.get() && generation.get() == myGen) {
                    stopProgressPolling()
                    releaseFocusLease()
                    notifyPlaybackFailed(detail)
                }
            }
            player.prepareAsync()
        }.onFailure {
            releaseSpecificPlayer(player, null)
            releaseFocusLease()
            Log.w("Bistre", "Audio playback failed: Could not start '$path' (${it.message}). Check that the file exists.")
        }.isSuccess
    }

    fun pause(): Boolean {
        val player = activePlayer ?: return false
        if (!activePrepared || activePaused) return false
        return runCatching {
            player.pause()
            activePaused = true
            stopProgressPolling()
            emitProgress(player, isPlaying = false)
            true
        }.getOrDefault(false)
    }

    fun resume(): Boolean {
        val player = activePlayer ?: return false
        if (!activePrepared) return false
        val myGen = generation.get()
        return runCatching {
            player.start()
            if (currentPlaybackRate != 1.0f) {
                player.setPlaybackSpeed(currentPlaybackRate)
            }
            activePaused = false
            emitProgress(player, isPlaying = true)
            startProgressPolling(myGen, player)
            true
        }.getOrDefault(false)
    }

    fun seekTo(positionMs: Long): Boolean {
        val player = activePlayer ?: return false
        if (!activePrepared) return false
        val clamped = positionMs.coerceIn(0L, Int.MAX_VALUE.toLong()).toInt()
        return runCatching {
            player.seekTo(clamped)
            emitProgress(player, isPlaying = !activePaused && player.isPlaying())
            true
        }.getOrDefault(false)
    }

    fun setPlaybackRate(rate: Double): Boolean {
        val safeRate = rate.coerceIn(0.25, 4.0).toFloat()
        currentPlaybackRate = safeRate
        val player = activePlayer ?: return false
        if (!activePrepared) return true
        // Android MediaPlayer.setPlaybackParams can auto-start when paused; only apply live while playing.
        if (!activePaused) {
            runCatching { player.setPlaybackSpeed(safeRate) }
        }
        return true
    }

    fun probeAudioFile(path: String, barCount: Int, result: MethodChannel.Result) {
        if (destroyed.get() || path.isBlank()) {
            result.error("android_audio_probe_invalid", "Audio probe failed: Empty file path.", null)
            return
        }
        val safeBars = barCount.coerceIn(8, 128)
        ioExecutor.execute {
            val probeResult = runCatching { probeAudioFileSync(path, safeBars) }
            mainHandler.post {
                if (destroyed.get()) return@post
                probeResult.fold(
                    onSuccess = { payload -> result.success(payload) },
                    onFailure = { err ->
                        result.error(
                            "android_audio_probe_failed",
                            "Audio probe failed: ${err.message ?: err.javaClass.simpleName}.",
                            null,
                        )
                    },
                )
            }
        }
    }

    private fun probeAudioFileSync(path: String, barCount: Int): Map<String, Any> {
        val extractor = MediaExtractor()
        var codec: MediaCodec? = null
        try {
            extractor.setDataSource(path)
            var audioTrack = -1
            var format: MediaFormat? = null
            for (i in 0 until extractor.trackCount) {
                val trackFormat = extractor.getTrackFormat(i)
                val mime = trackFormat.getString(MediaFormat.KEY_MIME) ?: continue
                if (mime.startsWith("audio/")) {
                    audioTrack = i
                    format = trackFormat
                    break
                }
            }
            if (audioTrack < 0 || format == null) {
                throw IllegalStateException("No audio track found in file.")
            }
            extractor.selectTrack(audioTrack)
            val mime = format.getString(MediaFormat.KEY_MIME)!!
            var durationMs = if (format.containsKey(MediaFormat.KEY_DURATION)) {
                max(0L, format.getLong(MediaFormat.KEY_DURATION) / 1000L)
            } else {
                0L
            }
            var sampleRate = if (format.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                format.getInteger(MediaFormat.KEY_SAMPLE_RATE)
            } else {
                44100
            }
            var channels = if (format.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                max(1, format.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
            } else {
                1
            }

            codec = MediaCodec.createDecoderByType(mime)
            codec.configure(format, null, null, 0)
            codec.start()

            val coarseBins = 512
            val coarsePeaks = ArrayList<Double>(coarseBins)
            val targetFramesPerBin = if (durationMs > 0L && sampleRate > 0) {
                max(1L, (durationMs * sampleRate.toLong()) / (1000L * coarseBins))
            } else {
                256L
            }
            var binPeak = 0.0
            var binFrames = 0L
            var totalFrames = 0L
            val maxFrames = 48_000L * 60L * 20L

            val info = MediaCodec.BufferInfo()
            var inputDone = false
            var outputDone = false
            while (!outputDone && totalFrames < maxFrames) {
                if (!inputDone) {
                    val inIdx = codec.dequeueInputBuffer(10_000L)
                    if (inIdx >= 0) {
                        val inBuf = codec.getInputBuffer(inIdx)
                        val sampleSize = if (inBuf != null) extractor.readSampleData(inBuf, 0) else -1
                        if (sampleSize < 0) {
                            codec.queueInputBuffer(inIdx, 0, 0, 0L, MediaCodec.BUFFER_FLAG_END_OF_STREAM)
                            inputDone = true
                        } else {
                            codec.queueInputBuffer(inIdx, 0, sampleSize, extractor.sampleTime, 0)
                            extractor.advance()
                        }
                    }
                }
                val outIdx = codec.dequeueOutputBuffer(info, 10_000L)
                when {
                    outIdx == MediaCodec.INFO_OUTPUT_FORMAT_CHANGED -> {
                        val outFmt = codec.outputFormat
                        if (outFmt.containsKey(MediaFormat.KEY_SAMPLE_RATE)) {
                            sampleRate = outFmt.getInteger(MediaFormat.KEY_SAMPLE_RATE)
                        }
                        if (outFmt.containsKey(MediaFormat.KEY_CHANNEL_COUNT)) {
                            channels = max(1, outFmt.getInteger(MediaFormat.KEY_CHANNEL_COUNT))
                        }
                    }
                    outIdx >= 0 -> {
                        val outBuf = codec.getOutputBuffer(outIdx)
                        if (outBuf != null && info.size > 0) {
                            outBuf.position(info.offset)
                            outBuf.limit(info.offset + info.size)
                            val shorts = outBuf.slice().order(ByteOrder.LITTLE_ENDIAN).asShortBuffer()
                            val count = shorts.remaining()
                            var i = 0
                            while (i + channels <= count) {
                                var framePeak = 0.0
                                for (ch in 0 until channels) {
                                    val v = abs(shorts.get(i + ch).toDouble()) / 32768.0
                                    if (v > framePeak) framePeak = v
                                }
                                if (framePeak > binPeak) binPeak = framePeak
                                binFrames++
                                totalFrames++
                                if (binFrames >= targetFramesPerBin) {
                                    coarsePeaks.add(binPeak)
                                    binPeak = 0.0
                                    binFrames = 0L
                                }
                                i += channels
                            }
                        }
                        codec.releaseOutputBuffer(outIdx, false)
                        if ((info.flags and MediaCodec.BUFFER_FLAG_END_OF_STREAM) != 0) {
                            outputDone = true
                        }
                    }
                }
            }
            if (binFrames > 0L) {
                coarsePeaks.add(binPeak)
            }
            if (durationMs <= 0L && sampleRate > 0 && totalFrames > 0L) {
                durationMs = (totalFrames * 1000L) / sampleRate.toLong()
            }

            val bars = DoubleArray(barCount)
            if (coarsePeaks.isNotEmpty()) {
                var maxPeak = 0.0
                for (i in 0 until barCount) {
                    val start = (i * coarsePeaks.size) / barCount
                    val end = max(start + 1, ((i + 1) * coarsePeaks.size) / barCount)
                    var bucket = 0.0
                    var j = start
                    while (j < end && j < coarsePeaks.size) {
                        if (coarsePeaks[j] > bucket) bucket = coarsePeaks[j]
                        j++
                    }
                    bars[i] = bucket
                    if (bucket > maxPeak) maxPeak = bucket
                }
                if (maxPeak > 1e-6) {
                    for (i in 0 until barCount) {
                        bars[i] = min(1.0, max(0.0, bars[i] / maxPeak))
                    }
                }
            }
            return mapOf(
                "durationMs" to durationMs,
                "peaks" to bars.toList(),
            )
        } finally {
            runCatching { codec?.stop() }
            runCatching { codec?.release() }
            runCatching { extractor.release() }
        }
    }

    fun stop() {
        stopProgressPolling()
        queuedWavChunks.clear()
        wavPipelineBusy = false
        generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = true, releaseFocus = true)
    }

    fun destroy() {
        destroyed.set(true)
        stopProgressPolling()
        queuedWavChunks.clear()
        wavPipelineBusy = false
        generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = false, releaseFocus = true)
    }

    private fun releaseSpecificPlayer(player: PlayerHandle, tmp: File?) {
        runCatching { player.release() }
        if (activePlayer === player) {
            activePlayer = null
            activePrepared = false
            activePaused = false
            stopProgressPolling()
        }
        if (tmp != null) {
            if (currentTempWav === tmp) currentTempWav = null
            runCatching { tmp.delete() }
        }
    }

    private fun releasePlayerInternal(completePendingWith: Boolean?, releaseFocus: Boolean) {
        stopProgressPolling()
        activePrepared = false
        activePaused = false
        if (completePendingWith != null) {
            completePendingWav(completePendingWith)
        }
        val active = activePlayer
        activePlayer = null
        runCatching { active?.release() }
        val tmp = currentTempWav
        currentTempWav = null
        runCatching { tmp?.delete() }
        if (releaseFocus) {
            releaseFocusLease()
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
        private const val PROGRESS_POLL_INTERVAL_MS = 60L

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
