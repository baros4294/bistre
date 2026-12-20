package dev.bistre.bistre_app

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
 * Every new playback request, stop call, or activity destruction increments [generation] so
 * in-flight background temp-file writes and asynchronous `MediaPlayer.prepareAsync()` completions
 * for cancelled clips immediately release resources and delete temp WAV files without calling
 * `MediaPlayer.start()`.
 */
class AndroidAudioPlayer(
    private val cacheDirProvider: () -> File,
    private val ioExecutor: Executor,
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
    private val onPlaybackFailed: () -> Unit,
    private val playerFactory: () -> PlayerHandle = { RealMediaPlayerHandle() },
) {
    interface PlayerHandle {
        fun setDataSource(path: String)
        fun setOnPreparedListener(listener: () -> Unit)
        fun setOnCompletionListener(listener: () -> Unit)
        fun setOnErrorListener(listener: () -> Unit)
        fun prepareAsync()
        fun start()
        fun release()
    }

    private class RealMediaPlayerHandle : PlayerHandle {
        private val inner = MediaPlayer()
        override fun setDataSource(path: String) = inner.setDataSource(path)
        override fun setOnPreparedListener(listener: () -> Unit) {
            inner.setOnPreparedListener { listener() }
        }
        override fun setOnCompletionListener(listener: () -> Unit) {
            inner.setOnCompletionListener { listener() }
        }
        override fun setOnErrorListener(listener: () -> Unit) {
            inner.setOnErrorListener { _, _, _ ->
                listener()
                true
            }
        }
        override fun prepareAsync() = inner.prepareAsync()
        override fun start() = inner.start()
        override fun release() = inner.release()
    }

    private val generation = AtomicLong(0L)
    private val destroyed = AtomicBoolean(false)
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
            result.success(!destroyed.get())
            return
        }
        val myGen = generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = true)
        if (waitForCompletion) {
            pendingWavResult = result
        } else {
            result.success(true)
        }
        val cache = cacheDirProvider()
        ioExecutor.execute {
            if (destroyed.get() || generation.get() != myGen) {
                mainHandler.post {
                    if (generation.get() == myGen) completePendingWav(true)
                }
                return@execute
            }
            val tmp = runCatching {
                File.createTempFile("bistre_audio_", ".wav", cache).apply {
                    writeBytes(bytes)
                }
            }.getOrNull()
            if (tmp == null) {
                mainHandler.post {
                    if (generation.get() == myGen) completePendingWav(false)
                }
                return@execute
            }
            if (destroyed.get() || generation.get() != myGen) {
                runCatching { tmp.delete() }
                mainHandler.post {
                    if (generation.get() == myGen) completePendingWav(true)
                }
                return@execute
            }
            mainHandler.post {
                if (destroyed.get() || generation.get() != myGen) {
                    runCatching { tmp.delete() }
                    return@post
                }
                releasePlayerInternal(completePendingWith = null)
                currentTempWav = tmp
                val player = playerFactory()
                val ok = runCatching {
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
                        if (generation.get() == myGen) completePendingWav(true)
                    }
                    player.setOnErrorListener {
                        releaseSpecificPlayer(player, tmp)
                        if (!destroyed.get() && generation.get() == myGen) {
                            onPlaybackFailed()
                            completePendingWav(false)
                        }
                    }
                    player.prepareAsync()
                }.isSuccess
                if (!ok) {
                    releaseSpecificPlayer(player, tmp)
                    if (generation.get() == myGen) completePendingWav(false)
                }
            }
        }
    }

    fun playSound(path: String): Boolean {
        if (destroyed.get()) return false
        val myGen = generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = true)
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
            }
            player.setOnErrorListener {
                releaseSpecificPlayer(player, null)
                if (!destroyed.get() && generation.get() == myGen) {
                    onPlaybackFailed()
                }
            }
            player.prepareAsync()
        }.onFailure {
            releaseSpecificPlayer(player, null)
            Log.w("Bistre", "sound not played: ${it.message}")
        }.isSuccess
    }

    fun stop() {
        generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = true)
    }

    fun destroy() {
        destroyed.set(true)
        generation.incrementAndGet()
        releasePlayerInternal(completePendingWith = false)
    }

    private fun releaseSpecificPlayer(player: PlayerHandle, tmp: File?) {
        runCatching { player.release() }
        if (activePlayer === player) activePlayer = null
        if (tmp != null) {
            if (currentTempWav === tmp) currentTempWav = null
            runCatching { tmp.delete() }
        }
    }

    private fun releasePlayerInternal(completePendingWith: Boolean?) {
        if (completePendingWith != null) {
            completePendingWav(completePendingWith)
        }
        val active = activePlayer
        activePlayer = null
        runCatching { active?.release() }
        val tmp = currentTempWav
        currentTempWav = null
        runCatching { tmp?.delete() }
    }

    private fun completePendingWav(ok: Boolean) {
        val cb = pendingWavResult ?: return
        pendingWavResult = null
        cb.success(ok)
    }
}
