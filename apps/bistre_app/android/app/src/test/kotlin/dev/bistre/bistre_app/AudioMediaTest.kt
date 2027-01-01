package dev.bistre.bistre_app

import android.app.Activity
import android.app.Application
import android.media.AudioAttributes
import android.os.Handler
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import java.io.File
import java.util.concurrent.Executor

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AudioMediaTest {
    private lateinit var app: Application

    @Before
    fun setUp() {
        app = ApplicationProvider.getApplicationContext()
        app.cacheDir.listFiles()?.forEach { f ->
            if (f.name.startsWith("bistre_audio_")) f.delete()
        }
    }

    @Test
    fun playWavBytesCancellationGuardStopsStalePlaybackAndCleansTempFiles() {
        val pendingIo = ArrayDeque<Runnable>()
        val manualExecutor = Executor { runnable -> pendingIo.addLast(runnable) }
        val created = mutableListOf<FakePlayerHandle>()

        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = manualExecutor,
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = {},
            playerFactory = { FakePlayerHandle().also { created.add(it) } },
        )

        // Case 1: Cancelled before background temp-file write runs.
        val res1 = RecordingResult()
        player.playWavBytes(byteArrayOf(1, 2, 3, 4), waitForCompletion = true, result = res1)
        player.stop()
        while (pendingIo.isNotEmpty()) pendingIo.removeFirst().run()
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        assertEquals(1, res1.successValues.size)
        assertEquals(0, created.size)
        assertTrue(tempAudioFiles().isEmpty())

        // Case 2: Cancelled after prepareAsync() but before OnPreparedListener fires.
        val res2 = RecordingResult()
        player.playWavBytes(byteArrayOf(5, 6, 7, 8), waitForCompletion = true, result = res2)
        while (pendingIo.isNotEmpty()) pendingIo.removeFirst().run()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, created.size)
        val firstHandle = created.first()
        assertEquals(0, firstHandle.startCount)

        player.stop()
        // Late prepared callback from the cancelled generation must NEVER call start().
        firstHandle.firePrepared()
        assertEquals(0, firstHandle.startCount)
        assertTrue(firstHandle.releaseCount >= 1)
        assertTrue(tempAudioFiles().isEmpty())
    }

    @Test
    fun playWavBytesAfterDestroyRefusesPlayback() {
        val manualExecutor = Executor { it.run() }
        val created = mutableListOf<FakePlayerHandle>()
        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = manualExecutor,
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = {},
            playerFactory = { FakePlayerHandle().also { created.add(it) } },
        )
        player.destroy()
        val res = RecordingResult()
        player.playWavBytes(byteArrayOf(9, 9, 9), waitForCompletion = true, result = res)
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        assertEquals(listOf(false), res.successValues)
        assertEquals(0, created.size)
        assertTrue(tempAudioFiles().isEmpty())
        assertFalse(player.playSound("/nonexistent.wav"))
    }

    @Test
    fun speechDictationForwardsActiveAppLocaleTag() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val dictation = AndroidSpeechDictation(activity, requestAudioPermission = {})
        dictation.start(RecordingResult(), localeTag = "vi")
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals("vi", dictation.resolvedLanguageTag())
        dictation.destroy()
    }

    @Test
    fun speechDictationRoutesPermissionCallbackAndDenial() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        var requestCount = 0
        val dictation = AndroidSpeechDictation(
            activity = activity,
            requestAudioPermission = { requestCount++ },
        )
        val deniedResult = RecordingResult()
        dictation.start(deniedResult, localeTag = "en")
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, requestCount)
        assertTrue(deniedResult.successValues.isEmpty())

        dictation.onPermissionResult(granted = false)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf("__bistre_status:mic_unavailable"), deniedResult.successValues)

        val cancelledResult = RecordingResult()
        dictation.start(cancelledResult, localeTag = "en")
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(2, requestCount)

        dictation.stop()
        dictation.onPermissionResult(granted = true)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf("__bistre_status:cancelled"), cancelledResult.successValues)
        dictation.destroy()
    }

    @Test
    fun speechDictationEmitsLivePartialsAndFastCommitsOnStop() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val app = ApplicationProvider.getApplicationContext<android.app.Application>()
        Shadows.shadowOf(app).grantPermissions(android.Manifest.permission.RECORD_AUDIO)

        var capturedListener: android.speech.RecognitionListener? = null
        val fakeRecognizer = object : AndroidSpeechDictation.RecognizerHandle {
            override fun setRecognitionListener(listener: android.speech.RecognitionListener) {
                capturedListener = listener
            }
            override fun startListening(intent: android.content.Intent) {}
            override fun stopListening() {}
            override fun cancel() {}
            override fun destroy() {}
        }
        val partials = mutableListOf<String>()
        val dictation = AndroidSpeechDictation(
            activity = activity,
            requestAudioPermission = {},
            onPartialResult = { partials.add(it) },
            recognizerFactory = { fakeRecognizer },
        )

        val fastResult = RecordingResult()
        dictation.start(fastResult, localeTag = "en")
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        val partialBundle = android.os.Bundle().apply {
            putStringArrayList(
                android.speech.SpeechRecognizer.RESULTS_RECOGNITION,
                arrayListOf("hello fast stop"),
            )
        }
        capturedListener?.onPartialResults(partialBundle)
        assertEquals(listOf("hello fast stop"), partials)

        // Stop with non-empty partial commits within the 220 ms fast-stop window, not 900 ms.
        dictation.stop()
        Shadows.shadowOf(Looper.getMainLooper()).idleFor(
            java.time.Duration.ofMillis(AndroidSpeechDictation.STOP_FALLBACK_WITH_PARTIAL_MS + 10L),
        )
        assertEquals(listOf("hello fast stop"), fastResult.successValues)

        // Stop with empty partial keeps the full 900 ms fallback window.
        val emptyResult = RecordingResult()
        dictation.start(emptyResult, localeTag = "en")
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        dictation.stop()
        Shadows.shadowOf(Looper.getMainLooper()).idleFor(
            java.time.Duration.ofMillis(AndroidSpeechDictation.STOP_FALLBACK_WITH_PARTIAL_MS + 50L),
        )
        assertTrue(emptyResult.successValues.isEmpty())
        Shadows.shadowOf(Looper.getMainLooper()).idleFor(
            java.time.Duration.ofMillis(AndroidSpeechDictation.STOP_FALLBACK_EMPTY_MS),
        )
        assertEquals(listOf("__bistre_status:cancelled"), emptyResult.successValues)
        dictation.destroy()
    }

    @Test
    fun speechDictationFallsBackOnceToOnDeviceOnNetworkErrorsAndPreservesPartialPrefix() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        Shadows.shadowOf(app).grantPermissions(android.Manifest.permission.RECORD_AUDIO)

        data class CreatedRecognizer(
            val useOnDevice: Boolean,
            var listener: android.speech.RecognitionListener? = null,
            var startedIntent: android.content.Intent? = null,
        )

        val created = mutableListOf<CreatedRecognizer>()
        val partials = mutableListOf<String>()
        val dictation = AndroidSpeechDictation(
            activity = activity,
            requestAudioPermission = {},
            onPartialResult = { partials.add(it) },
            recognizerFactory = { useOnDevice ->
                val rec = CreatedRecognizer(useOnDevice)
                created.add(rec)
                object : AndroidSpeechDictation.RecognizerHandle {
                    override fun setRecognitionListener(listener: android.speech.RecognitionListener) {
                        rec.listener = listener
                    }
                    override fun startListening(intent: android.content.Intent) {
                        rec.startedIntent = intent
                    }
                    override fun stopListening() {}
                    override fun cancel() {}
                    override fun destroy() {}
                }
            },
            isOnDeviceAvailable = { true },
            isNetworkOnline = { true },
        )

        fun speechBundle(text: String) = android.os.Bundle().apply {
            putStringArrayList(android.speech.SpeechRecognizer.RESULTS_RECOGNITION, arrayListOf(text))
        }

        // Network drop mid-utterance falls back to on-device with EXTRA_PREFER_OFFLINE and preserves prefix.
        val result1 = RecordingResult()
        dictation.start(result1, localeTag = "en")
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, created.size)
        assertFalse(created[0].useOnDevice)
        assertFalse(
            created[0].startedIntent!!.getBooleanExtra(
                android.speech.RecognizerIntent.EXTRA_PREFER_OFFLINE,
                false,
            ),
        )

        created[0].listener!!.onPartialResults(speechBundle("hello"))
        created[0].listener!!.onError(android.speech.SpeechRecognizer.ERROR_NETWORK)

        assertEquals(2, created.size)
        assertTrue(created[1].useOnDevice)
        assertTrue(
            created[1].startedIntent!!.getBooleanExtra(
                android.speech.RecognizerIntent.EXTRA_PREFER_OFFLINE,
                false,
            ),
        )
        created[1].listener!!.onPartialResults(speechBundle("world"))
        created[1].listener!!.onResults(speechBundle("world today"))
        assertEquals(listOf("hello", "hello world"), partials)
        assertEquals(listOf("hello world today"), result1.successValues)

        // ERROR_NETWORK_TIMEOUT, ERROR_SERVER, and ERROR_SERVER_DISCONNECTED all trigger offline fallback.
        for (errCode in listOf(
            android.speech.SpeechRecognizer.ERROR_NETWORK_TIMEOUT,
            android.speech.SpeechRecognizer.ERROR_SERVER,
            android.speech.SpeechRecognizer.ERROR_SERVER_DISCONNECTED,
        )) {
            created.clear()
            val res = RecordingResult()
            dictation.start(res, localeTag = "en")
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            created[0].listener!!.onError(errCode)
            assertEquals(2, created.size)
            assertTrue(created[1].useOnDevice)
            assertTrue(
                created[1].startedIntent!!.getBooleanExtra(
                    android.speech.RecognizerIntent.EXTRA_PREFER_OFFLINE,
                    false,
                ),
            )
            created[1].listener!!.onResults(speechBundle("recovered $errCode"))
            assertEquals(listOf("recovered $errCode"), res.successValues)
        }
        dictation.destroy()
    }

    @Test
    fun speechDictationGuardsAgainstInfiniteRetryAndStartsOfflineWhenDisconnected() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        Shadows.shadowOf(app).grantPermissions(android.Manifest.permission.RECORD_AUDIO)

        data class CreatedRecognizer(
            val useOnDevice: Boolean,
            var listener: android.speech.RecognitionListener? = null,
            var startedIntent: android.content.Intent? = null,
        )

        val created = mutableListOf<CreatedRecognizer>()
        var online = true
        val dictation = AndroidSpeechDictation(
            activity = activity,
            requestAudioPermission = {},
            recognizerFactory = { useOnDevice ->
                val rec = CreatedRecognizer(useOnDevice)
                created.add(rec)
                object : AndroidSpeechDictation.RecognizerHandle {
                    override fun setRecognitionListener(listener: android.speech.RecognitionListener) {
                        rec.listener = listener
                    }
                    override fun startListening(intent: android.content.Intent) {
                        rec.startedIntent = intent
                    }
                    override fun stopListening() {}
                    override fun cancel() {}
                    override fun destroy() {}
                }
            },
            isOnDeviceAvailable = { true },
            isNetworkOnline = { online },
        )

        // Single-fallback guard: if the offline fallback also errors, do not retry a third time.
        val guardResult = RecordingResult()
        dictation.start(guardResult, localeTag = "en")
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        created[0].listener!!.onError(android.speech.SpeechRecognizer.ERROR_NETWORK)
        assertEquals(2, created.size)
        created[1].listener!!.onError(android.speech.SpeechRecognizer.ERROR_NETWORK)
        assertEquals(2, created.size)
        assertEquals(listOf("__bistre_status:no_speech"), guardResult.successValues)

        // Offline start: starts directly on on-device recognizer with EXTRA_PREFER_OFFLINE = true.
        created.clear()
        online = false
        val offlineResult = RecordingResult()
        dictation.start(offlineResult, localeTag = "en")
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, created.size)
        assertTrue(created[0].useOnDevice)
        assertTrue(
            created[0].startedIntent!!.getBooleanExtra(
                android.speech.RecognizerIntent.EXTRA_PREFER_OFFLINE,
                false,
            ),
        )
        val bundle = android.os.Bundle().apply {
            putStringArrayList(
                android.speech.SpeechRecognizer.RESULTS_RECOGNITION,
                arrayListOf("offline note"),
            )
        }
        created[0].listener!!.onResults(bundle)
        assertEquals(listOf("offline note"), offlineResult.successValues)
        dictation.destroy()
    }

    @Test
    fun micCaptureRoutesPermissionCallbackAndSupersedesPendingRequest() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        var requestCount = 0
        val capture = AndroidMicCapture(
            activity = activity,
            requestAudioPermission = { requestCount++ },
            onPcmChunk = {},
        )
        val firstResult = RecordingResult()
        capture.start(firstResult)
        assertEquals(1, requestCount)
        assertTrue(firstResult.successValues.isEmpty())

        val secondResult = RecordingResult()
        capture.start(secondResult)
        assertEquals(2, requestCount)
        assertEquals(listOf(false), firstResult.successValues)
        assertTrue(secondResult.successValues.isEmpty())

        capture.onPermissionResult(granted = false)
        assertEquals(listOf(false), secondResult.successValues)
        capture.destroy()
    }

    @Test
    fun audioPlayerSetsSpeechAttributesAndDetectsContainerExtensions() {
        val attrs = AndroidAudioPlayer.speechAudioAttributes()
        assertEquals(AudioAttributes.USAGE_MEDIA, attrs.usage)
        assertEquals(AudioAttributes.CONTENT_TYPE_SPEECH, attrs.contentType)

        assertEquals(".wav", AndroidAudioPlayer.detectAudioExtension("RIFF\u0000\u0000\u0000\u0000WAVE".toByteArray()))
        assertEquals(".mp3", AndroidAudioPlayer.detectAudioExtension("ID3\u0004\u0000\u0000".toByteArray()))
        assertEquals(".mp3", AndroidAudioPlayer.detectAudioExtension(byteArrayOf(0xFF.toByte(), 0xFB.toByte(), 0x90.toByte(), 0x00)))
        assertEquals(".ogg", AndroidAudioPlayer.detectAudioExtension("OggS\u0000\u0002".toByteArray()))
        assertEquals(".flac", AndroidAudioPlayer.detectAudioExtension("fLaC\u0000\u0000".toByteArray()))
        assertEquals(".m4a", AndroidAudioPlayer.detectAudioExtension(byteArrayOf(0, 0, 0, 0x20, 'f'.code.toByte(), 't'.code.toByte(), 'y'.code.toByte(), 'p'.code.toByte())))

        val paths = mutableListOf<String>()
        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = Executor { it.run() },
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = {},
            playerFactory = {
                object : AndroidAudioPlayer.PlayerHandle {
                    override fun setDataSource(path: String) {
                        paths.add(path)
                    }
                    override fun setOnPreparedListener(listener: () -> Unit) {}
                    override fun setOnCompletionListener(listener: () -> Unit) {}
                    override fun setOnErrorListener(listener: (Int, Int) -> Unit) {}
                    override fun prepareAsync() {}
                    override fun start() {}
                    override fun release() {}
                }
            },
        )
        player.playWavBytes("ID3\u0004\u0000\u0000mp3".toByteArray(), waitForCompletion = false, result = RecordingResult())
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, paths.size)
        assertTrue(paths.first().endsWith(".mp3"))
        player.destroy()
    }

    @Test
    fun micCaptureStopJoinsCaptureThreadBeforeReturning() {
        val activity = Robolectric.buildActivity(Activity::class.java).setup().get()
        val capture = AndroidMicCapture(
            activity = activity,
            requestAudioPermission = {},
            onPcmChunk = {},
        )
        var threadExited = false
        val started = java.util.concurrent.CountDownLatch(1)
        val worker = Thread {
            started.countDown()
            try {
                Thread.sleep(5_000L)
            } catch (_: InterruptedException) {
                threadExited = true
            }
        }
        worker.start()
        assertTrue(started.await(2, java.util.concurrent.TimeUnit.SECONDS))
        val recField = AndroidMicCapture::class.java.getDeclaredField("captureThread")
        recField.isAccessible = true
        recField.set(capture, worker)

        capture.stop()
        assertTrue("captureThread must be joined on stop()", threadExited)
        assertFalse("captureThread must not remain alive after stop()", worker.isAlive)
        capture.destroy()
    }

    @Test
    fun streamingPlayWavBytesQueuesChunksSequentiallyAndClearsOnStop() {
        val pendingIo = ArrayDeque<Runnable>()
        val manualExecutor = Executor { runnable -> pendingIo.addLast(runnable) }
        val created = mutableListOf<FakePlayerHandle>()
        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = manualExecutor,
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = {},
            playerFactory = { FakePlayerHandle().also { created.add(it) } },
        )

        val emptyRes = RecordingResult()
        player.playWavBytes(ByteArray(0), waitForCompletion = false, result = emptyRes)
        assertEquals(listOf(false), emptyRes.successValues)

        val r1 = RecordingResult()
        val r2 = RecordingResult()
        val r3 = RecordingResult()
        player.playWavBytes(byteArrayOf(1, 2, 3, 4), waitForCompletion = false, result = r1)
        player.playWavBytes(byteArrayOf(5, 6, 7, 8), waitForCompletion = false, result = r2)
        player.playWavBytes(byteArrayOf(9, 10, 11, 12), waitForCompletion = false, result = r3)
        assertEquals(listOf(true), r1.successValues)
        assertEquals(listOf(true), r2.successValues)
        assertEquals(listOf(true), r3.successValues)

        while (pendingIo.isNotEmpty()) pendingIo.removeFirst().run()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, created.size)
        val first = created[0]
        first.firePrepared()
        assertEquals(1, first.startCount)
        assertEquals(0, first.releaseCount)

        first.fireCompletion()
        while (pendingIo.isNotEmpty()) pendingIo.removeFirst().run()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(2, created.size)
        val second = created[1]
        second.firePrepared()
        assertEquals(1, second.startCount)

        player.stop()
        while (pendingIo.isNotEmpty()) pendingIo.removeFirst().run()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(2, created.size)
        assertTrue(second.releaseCount >= 1)
        assertTrue(tempAudioFiles().isEmpty())
        player.destroy()
    }

    @Test
    fun playWavBytesSurfacesMediaPlayerErrorCodesAndMicBufferHonorsMinBuf() {
        val created = mutableListOf<FakePlayerHandle>()
        var failCount = 0
        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = Executor { it.run() },
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = { failCount++ },
            playerFactory = { FakePlayerHandle().also { created.add(it) } },
        )
        val res = RecordingResult()
        player.playWavBytes(byteArrayOf(1, 2, 3, 4), waitForCompletion = true, result = res)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, created.size)
        created.first().fireError(what = 1, extra = -1004)
        assertEquals(1, failCount)
        assertEquals(listOf("android_media_player_error"), res.errorCodes)
        assertTrue(res.errorMessages.firstOrNull().orEmpty().contains("what=1, extra=-1004"))
        player.destroy()

        assertEquals(AndroidMicCapture.CHUNK_BYTES * 2, AndroidMicCapture.computeBufferBytes(1024))
        assertEquals(65_536, AndroidMicCapture.computeBufferBytes(65_536))
    }

    @Test
    fun playSoundSupportsPauseResumeSeekRateWithoutAutoStartWhilePaused() {
        val created = mutableListOf<FakePlayerHandle>()
        val progressEvents = mutableListOf<Triple<Long, Long, Boolean>>()
        var completedCount = 0
        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = Executor { it.run() },
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = {},
            playerFactory = { FakePlayerHandle().also { created.add(it) } },
            onPlaybackProgress = { pos, dur, playing ->
                progressEvents.add(Triple(pos, dur, playing))
            },
            onPlaybackCompleted = { completedCount++ },
        )

        assertTrue(player.playSound("/tmp/clip.wav", startPositionMs = 1500L, playbackRate = 1.25))
        assertEquals(1, created.size)
        val handle = created.first()
        handle.mockDuration = 6000
        handle.firePrepared()

        assertEquals(1500, handle.lastSeekMs)
        assertEquals(1, handle.startCount)
        assertEquals(1.25f, handle.lastSpeed)
        assertTrue(progressEvents.isNotEmpty())

        assertTrue(player.pause())
        assertEquals(1, handle.pauseCount)

        // Changing rate while paused must NOT call setPlaybackSpeed until resume.
        val speedCallsBefore = handle.speedCallCount
        assertTrue(player.setPlaybackRate(1.5))
        assertEquals(speedCallsBefore, handle.speedCallCount)

        assertTrue(player.seekTo(2400L))
        assertEquals(2400, handle.lastSeekMs)

        assertTrue(player.resume())
        assertEquals(2, handle.startCount)
        assertEquals(1.5f, handle.lastSpeed)

        handle.fireCompletion()
        assertEquals(1, completedCount)
        player.destroy()
    }

    private fun tempAudioFiles(): List<File> =
        app.cacheDir.listFiles()?.filter { it.name.startsWith("bistre_audio_") }.orEmpty()

    private class FakePlayerHandle : AndroidAudioPlayer.PlayerHandle {
        var startCount = 0
        var pauseCount = 0
        var releaseCount = 0
        var lastSeekMs = 0
        var lastSpeed = 1.0f
        var speedCallCount = 0
        var mockDuration = 0
        var mockPlaying = false
        private var onPrepared: (() -> Unit)? = null
        private var onCompletion: (() -> Unit)? = null
        private var onError: ((Int, Int) -> Unit)? = null
        override fun setDataSource(path: String) {}
        override fun setOnPreparedListener(listener: () -> Unit) {
            onPrepared = listener
        }
        override fun setOnCompletionListener(listener: () -> Unit) {
            onCompletion = listener
        }
        override fun setOnErrorListener(listener: (Int, Int) -> Unit) {
            onError = listener
        }
        override fun prepareAsync() {}
        override fun start() {
            startCount++
            mockPlaying = true
        }
        override fun pause() {
            pauseCount++
            mockPlaying = false
        }
        override fun seekTo(msec: Int) {
            lastSeekMs = msec
        }
        override fun duration(): Int = mockDuration
        override fun currentPosition(): Int = lastSeekMs
        override fun isPlaying(): Boolean = mockPlaying
        override fun setPlaybackSpeed(speed: Float) {
            lastSpeed = speed
            speedCallCount++
        }
        override fun release() {
            releaseCount++
            mockPlaying = false
        }
        fun firePrepared() {
            onPrepared?.invoke()
        }
        fun fireCompletion() {
            onCompletion?.invoke()
        }
        fun fireError(what: Int, extra: Int) {
            onError?.invoke(what, extra)
        }
    }

    private class RecordingResult : MethodChannel.Result {
        val successValues = mutableListOf<Any?>()
        val errorCodes = mutableListOf<String>()
        val errorMessages = mutableListOf<String?>()
        override fun success(result: Any?) {
            successValues.add(result)
        }
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            errorCodes.add(errorCode)
            errorMessages.add(errorMessage)
        }
        override fun notImplemented() {}
    }

    private fun buildTestPcm16Wav(sampleRateHz: Int = 44100, sampleCount: Int = 882): ByteArray {
        val dataLen = sampleCount * 2
        val out = ByteArray(44 + dataLen)
        val buf = java.nio.ByteBuffer.wrap(out).order(java.nio.ByteOrder.LITTLE_ENDIAN)
        "RIFF".toByteArray().copyInto(out, 0)
        buf.putInt(4, 36 + dataLen)
        "WAVE".toByteArray().copyInto(out, 8)
        "fmt ".toByteArray().copyInto(out, 12)
        buf.putInt(16, 16)
        buf.putShort(20, 1) // PCM
        buf.putShort(22, 1) // mono
        buf.putInt(24, sampleRateHz)
        buf.putInt(28, sampleRateHz * 2)
        buf.putShort(32, 2)
        buf.putShort(34, 16)
        "data".toByteArray().copyInto(out, 36)
        buf.putInt(40, dataLen)
        for (i in 0 until sampleCount) {
            buf.putShort(44 + i * 2, ((i % 32) * 100).toShort())
        }
        return out
    }

    private class FakeNotificationTrack : AndroidNotificationSoundPlayer.TrackHandle {
        var writtenBytes = 0
        var playCount = 0
        var releaseCount = 0
        override fun writePcm(pcm: ByteArray): Int {
            writtenBytes += pcm.size
            return pcm.size
        }
        override fun play() {
            playCount++
        }
        override fun stopAndRelease() {
            releaseCount++
        }
    }

    @Test
    fun notificationSoundPlayerParsesPcmWavPlaysInMemoryAndRespectsQuietMode() {
        val tracks = mutableListOf<FakeNotificationTrack>()
        var quiet = false
        val player = AndroidNotificationSoundPlayer(
            appContext = app,
            mainHandler = Handler(Looper.getMainLooper()),
            quietChecker = { quiet },
            trackFactory = { FakeNotificationTrack().also { tracks.add(it) } },
        )
        val wav = buildTestPcm16Wav()

        // Normal mode plays in-memory PCM with zero temp files.
        assertTrue(player.play(wav, respectSystemQuiet = true))
        assertEquals(1, tracks.size)
        assertEquals(882 * 2, tracks[0].writtenBytes)
        assertEquals(1, tracks[0].playCount)
        assertTrue(tempAudioFiles().isEmpty())

        // Quiet mode suppresses background alert chimes, while explicit preview still plays.
        quiet = true
        assertFalse(player.play(wav, respectSystemQuiet = true))
        assertEquals(1, tracks.size)

        assertTrue(player.play(wav, respectSystemQuiet = false))
        assertEquals(2, tracks.size)
        assertEquals(1, tracks[0].releaseCount)
        assertEquals(1, tracks[1].playCount)

        // Malformed WAV bytes fail closed without allocating a track.
        assertFalse(player.play(byteArrayOf(1, 2, 3, 4), respectSystemQuiet = false))
        assertEquals(2, tracks.size)

        // Destroy stops active track and rejects further playback.
        player.destroy()
        assertEquals(1, tracks[1].releaseCount)
        assertFalse(player.play(wav, respectSystemQuiet = false))
        assertEquals(2, tracks.size)
    }
}
