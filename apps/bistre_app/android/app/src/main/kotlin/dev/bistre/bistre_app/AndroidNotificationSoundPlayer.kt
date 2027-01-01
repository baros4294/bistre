package dev.bistre.bistre_app

import android.app.NotificationManager
import android.content.Context
import android.media.AudioAttributes
import android.media.AudioFormat
import android.media.AudioManager
import android.media.AudioTrack
import android.os.Handler
import android.util.Log
import androidx.core.app.NotificationManagerCompat
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong

/**
 * Low-latency in-memory notification chime player for Android using `AudioTrack` (`MODE_STATIC`)
 * with `USAGE_NOTIFICATION_EVENT` and `CONTENT_TYPE_SONIFICATION`.
 *
 * Design invariants:
 * - Decodes 16-bit PCM RIFF/WAVE bytes directly in RAM (zero temp files, zero `MediaPlayer`).
 * - Plays on Android's notification stream without stealing `AUDIOFOCUS_GAIN` from active media.
 * - Respects system silent/vibrate ringer mode, Do Not Disturb interruption filter, and app
 *   notification settings whenever [respectSystemQuiet] is true.
 * - Generation-guarded release prevents stale callbacks from releasing newer tracks or leaking
 *   native `AudioTrack` instances across rapid previews or activity destruction.
 */
internal class AndroidNotificationSoundPlayer(
    private val appContext: Context,
    private val mainHandler: Handler,
    private val quietChecker: (Context) -> Boolean = Companion::isSystemQuiet,
    private val trackFactory: (ParsedPcmWav) -> TrackHandle? = Companion::createSystemTrack,
) {
    internal class ParsedPcmWav(
        val sampleRateHz: Int,
        val channels: Int,
        val pcmBytes: ByteArray,
    ) {
        val durationMs: Long
            get() {
                val frameBytes = channels * 2L
                if (frameBytes <= 0L || sampleRateHz <= 0) return 0L
                val frames = pcmBytes.size.toLong() / frameBytes
                return (frames * 1000L) / sampleRateHz.toLong()
            }
    }

    internal interface TrackHandle {
        fun writePcm(pcm: ByteArray): Int
        fun play()
        fun stopAndRelease()
    }

    private val lock = Any()
    private val generation = AtomicLong(0L)
    private val destroyed = AtomicBoolean(false)
    private var activeTrack: TrackHandle? = null
    private var pendingRelease: Runnable? = null

    /**
     * Plays 16-bit PCM WAV [wavBytes] on Android's notification stream.
     *
     * Returns `false` cleanly when [respectSystemQuiet] is true and the device is silent/DND,
     * when the player has been destroyed, or when [wavBytes] is malformed or hardware init fails.
     */
    fun play(wavBytes: ByteArray, respectSystemQuiet: Boolean): Boolean {
        if (destroyed.get()) return false
        if (respectSystemQuiet && quietChecker(appContext)) return false
        val parsed = parsePcm16Wav(wavBytes) ?: return false

        val gen = generation.incrementAndGet()
        val previous = detachActiveLocked()
        previous?.stopAndRelease()

        val handle = runCatching { trackFactory(parsed) }
            .onFailure { err ->
                Log.w("Bistre", "Notification chime track init failed: ${err.message}")
            }
            .getOrNull()
            ?: return false

        val written = runCatching { handle.writePcm(parsed.pcmBytes) }
            .onFailure { err ->
                Log.w("Bistre", "Notification chime PCM write failed: ${err.message}")
            }
            .getOrDefault(-1)
        if (written < parsed.pcmBytes.size) {
            handle.stopAndRelease()
            return false
        }

        val started = runCatching {
            handle.play()
            true
        }.onFailure { err ->
            Log.w("Bistre", "Notification chime playback start failed: ${err.message}")
            handle.stopAndRelease()
        }.getOrDefault(false)
        if (!started) return false

        val releaseTask = Runnable {
            releaseIfGenerationMatches(gen)
        }
        val installed = synchronized(lock) {
            if (destroyed.get() || generation.get() != gen) {
                false
            } else {
                activeTrack = handle
                pendingRelease = releaseTask
                true
            }
        }
        if (!installed) {
            handle.stopAndRelease()
            return false
        }

        val delayMs = (parsed.durationMs + RELEASE_GRACE_MS).coerceIn(MIN_RELEASE_DELAY_MS, MAX_RELEASE_DELAY_MS)
        mainHandler.postDelayed(releaseTask, delayMs)
        return true
    }

    fun stop() {
        generation.incrementAndGet()
        val previous = detachActiveLocked()
        previous?.stopAndRelease()
    }

    fun destroy() {
        destroyed.set(true)
        stop()
    }

    private fun releaseIfGenerationMatches(expectedGen: Long) {
        val toRelease = synchronized(lock) {
            if (generation.get() != expectedGen) return
            pendingRelease = null
            val current = activeTrack
            activeTrack = null
            current
        }
        toRelease?.stopAndRelease()
    }

    private fun detachActiveLocked(): TrackHandle? = synchronized(lock) {
        pendingRelease?.let { mainHandler.removeCallbacks(it) }
        pendingRelease = null
        val current = activeTrack
        activeTrack = null
        current
    }

    private class SystemAudioTrackHandle(
        private val track: AudioTrack,
    ) : TrackHandle {
        override fun writePcm(pcm: ByteArray): Int =
            track.write(pcm, 0, pcm.size, AudioTrack.WRITE_BLOCKING)

        override fun play() {
            track.play()
        }

        override fun stopAndRelease() {
            runCatching {
                if (track.playState == AudioTrack.PLAYSTATE_PLAYING) {
                    track.stop()
                }
            }
            runCatching { track.release() }
        }
    }

    companion object {
        private const val MIN_WAV_BYTES = 44
        internal const val MAX_WAV_BYTES = 512 * 1024
        private const val MIN_SAMPLE_RATE_HZ = 8_000
        private const val MAX_SAMPLE_RATE_HZ = 96_000
        private const val RELEASE_GRACE_MS = 200L
        private const val MIN_RELEASE_DELAY_MS = 250L
        private const val MAX_RELEASE_DELAY_MS = 10_000L

        /**
         * Returns `true` when Android ringer mode is silent/vibrate, Do Not Disturb is active,
         * or app notifications are disabled.
         */
        internal fun isSystemQuiet(context: Context): Boolean {
            val audioManager = context.getSystemService(Context.AUDIO_SERVICE) as? AudioManager
            if (audioManager != null && audioManager.ringerMode != AudioManager.RINGER_MODE_NORMAL) {
                return true
            }
            val notifManager = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            if (notifManager != null &&
                notifManager.currentInterruptionFilter != NotificationManager.INTERRUPTION_FILTER_ALL
            ) {
                return true
            }
            if (!NotificationManagerCompat.from(context).areNotificationsEnabled()) {
                return true
            }
            return false
        }

        /**
         * Parses a bounded 16-bit PCM mono/stereo RIFF/WAVE payload in memory.
         * Returns `null` on truncated, oversized, non-PCM, or malformed headers.
         */
        internal fun parsePcm16Wav(bytes: ByteArray): ParsedPcmWav? {
            if (bytes.size < MIN_WAV_BYTES || bytes.size > MAX_WAV_BYTES) return null
            if (!matchesAscii(bytes, 0, "RIFF") || !matchesAscii(bytes, 8, "WAVE")) return null

            val buf = ByteBuffer.wrap(bytes).order(ByteOrder.LITTLE_ENDIAN)
            var audioFormat = -1
            var channels = -1
            var sampleRate = -1
            var bitsPerSample = -1
            var dataOffset = -1
            var dataSize = -1

            var offset = 12
            while (offset + 8 <= bytes.size) {
                val chunkSizeLong = buf.getInt(offset + 4).toLong() and 0xFFFF_FFFFL
                val payloadStart = offset + 8
                if (chunkSizeLong > (bytes.size - payloadStart).toLong()) return null
                val chunkSize = chunkSizeLong.toInt()

                if (matchesAscii(bytes, offset, "fmt ")) {
                    if (chunkSize < 16) return null
                    audioFormat = buf.getShort(payloadStart).toInt() and 0xFFFF
                    channels = buf.getShort(payloadStart + 2).toInt() and 0xFFFF
                    sampleRate = buf.getInt(payloadStart + 4)
                    bitsPerSample = buf.getShort(payloadStart + 14).toInt() and 0xFFFF
                } else if (matchesAscii(bytes, offset, "data")) {
                    dataOffset = payloadStart
                    dataSize = chunkSize
                    break
                }

                val paddedSize = chunkSize + (chunkSize and 1)
                val nextOffset = payloadStart + paddedSize
                if (nextOffset <= offset) return null
                offset = nextOffset
            }

            if (audioFormat != 1 || bitsPerSample != 16) return null
            if (channels !in 1..2) return null
            if (sampleRate !in MIN_SAMPLE_RATE_HZ..MAX_SAMPLE_RATE_HZ) return null
            val frameBytes = channels * 2
            if (dataOffset < 0 || dataSize <= 0 || dataSize % frameBytes != 0) return null
            if (dataOffset + dataSize > bytes.size) return null

            return ParsedPcmWav(
                sampleRateHz = sampleRate,
                channels = channels,
                pcmBytes = bytes.copyOfRange(dataOffset, dataOffset + dataSize),
            )
        }

        private fun matchesAscii(bytes: ByteArray, offset: Int, token: String): Boolean {
            if (offset + token.length > bytes.size) return false
            for (i in token.indices) {
                if (bytes[offset + i].toInt() != token[i].code) return false
            }
            return true
        }

        private fun createSystemTrack(wav: ParsedPcmWav): TrackHandle? {
            val channelMask = if (wav.channels == 1) {
                AudioFormat.CHANNEL_OUT_MONO
            } else {
                AudioFormat.CHANNEL_OUT_STEREO
            }
            val attributes = AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_NOTIFICATION_EVENT)
                .setContentType(AudioAttributes.CONTENT_TYPE_SONIFICATION)
                .build()
            val format = AudioFormat.Builder()
                .setEncoding(AudioFormat.ENCODING_PCM_16BIT)
                .setSampleRate(wav.sampleRateHz)
                .setChannelMask(channelMask)
                .build()
            val track = AudioTrack.Builder()
                .setAudioAttributes(attributes)
                .setAudioFormat(format)
                .setBufferSizeInBytes(wav.pcmBytes.size)
                .setTransferMode(AudioTrack.MODE_STATIC)
                .build()
            if (track.state != AudioTrack.STATE_INITIALIZED) {
                track.release()
                return null
            }
            return SystemAudioTrackHandle(track)
        }
    }
}
