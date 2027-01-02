package dev.bistre.bistre_app

import android.Manifest
import android.app.Activity
import android.app.Application
import android.media.AudioAttributes
import android.media.AudioManager
import android.media.AudioRecord
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import java.io.IOException
import java.net.InetAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.charset.StandardCharsets
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executor
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [34])
class AndroidBridgeHardeningTest {
    private lateinit var app: Application

    @Before
    fun setUp() {
        app = ApplicationProvider.getApplicationContext()
        app.cacheDir.listFiles()?.forEach { f ->
            if (f.name.startsWith("bistre_audio_")) f.delete()
        }
    }

    @Test
    fun audioFocusControllerHandlesFocusLossAndBecomingNoisyCleanly() {
        val abandonCount = AtomicInteger(0)
        val grantFocus = AtomicBoolean(true)
        val backend = object : AndroidAudioFocusController.FocusBackend {
            override fun requestFocus(
                attributes: AudioAttributes,
                focusGain: Int,
                listener: AudioManager.OnAudioFocusChangeListener,
            ): Boolean = grantFocus.get()

            override fun abandonFocus() {
                abandonCount.incrementAndGet()
            }
        }
        val controller = AndroidAudioFocusController(
            context = app,
            mainHandler = Handler(Looper.getMainLooper()),
            backend = backend,
        )

        val losses = mutableListOf<AndroidAudioFocusController.LossReason>()
        val lease1 = controller.acquireFocus(
            attributes = AndroidAudioPlayer.speechAudioAttributes(),
            listenForBecomingNoisy = true,
            onLoss = { losses.add(it) },
        )
        assertNotNull(lease1)
        assertTrue(controller.isFocusActiveForTest)
        assertTrue(controller.isNoisyReceiverRegisteredForTest)

        controller.simulateBecomingNoisyForTest()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf(AndroidAudioFocusController.LossReason.BECOMING_NOISY), losses)
        assertFalse(controller.isFocusActiveForTest)
        assertFalse(controller.isNoisyReceiverRegisteredForTest)
        assertEquals(1, abandonCount.get())

        // Focus denied path must not register receiver, mark active, or abandon focus.
        grantFocus.set(false)
        assertNull(
            controller.acquireFocus(
                attributes = AndroidAudioPlayer.speechAudioAttributes(),
                listenForBecomingNoisy = true,
                onLoss = { losses.add(it) },
            ),
        )
        assertFalse(controller.isFocusActiveForTest)
        assertFalse(controller.isNoisyReceiverRegisteredForTest)
        assertEquals(1, abandonCount.get())

        // Permanent loss path.
        grantFocus.set(true)
        val lease2 = controller.acquireFocus(
            attributes = AndroidAudioPlayer.speechAudioAttributes(),
            listenForBecomingNoisy = false,
            onLoss = { losses.add(it) },
        )
        assertNotNull(lease2)
        controller.simulateFocusChangeForTest(AudioManager.AUDIOFOCUS_LOSS)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(AndroidAudioFocusController.LossReason.PERMANENT_LOSS, losses.last())
        assertFalse(controller.isFocusActiveForTest)
        assertEquals(2, abandonCount.get())
    }

    @Test
    fun audioFocusControllerTracksMultiOwnerLeasesNoisyRefcountAndIdempotentRelease() {
        val requestCount = AtomicInteger(0)
        val abandonCount = AtomicInteger(0)
        val controller = AndroidAudioFocusController(
            context = app,
            mainHandler = Handler(Looper.getMainLooper()),
            backend = object : AndroidAudioFocusController.FocusBackend {
                override fun requestFocus(
                    attributes: AudioAttributes,
                    focusGain: Int,
                    listener: AudioManager.OnAudioFocusChangeListener,
                ): Boolean {
                    requestCount.incrementAndGet()
                    return true
                }

                override fun abandonFocus() {
                    abandonCount.incrementAndGet()
                }
            },
        )

        val owner1Losses = mutableListOf<AndroidAudioFocusController.LossReason>()
        val owner2Losses = mutableListOf<AndroidAudioFocusController.LossReason>()

        val lease1 = controller.acquireFocus(
            attributes = AndroidAudioPlayer.speechAudioAttributes(),
            listenForBecomingNoisy = false,
            onLoss = { owner1Losses.add(it) },
        )
        assertNotNull(lease1)
        assertEquals(1, requestCount.get())
        assertEquals(1, controller.activeLeaseCountForTest)
        assertTrue(controller.isFocusActiveForTest)
        assertFalse(controller.isNoisyReceiverRegisteredForTest)

        // Second owner shares existing OS focus without duplicate requestAudioFocus.
        val lease2 = controller.acquireFocus(
            attributes = AndroidMicCapture.micAudioAttributes(),
            focusGain = AudioManager.AUDIOFOCUS_GAIN_TRANSIENT,
            listenForBecomingNoisy = true,
            onLoss = { owner2Losses.add(it) },
        )
        assertNotNull(lease2)
        assertEquals(1, requestCount.get())
        assertEquals(2, controller.activeLeaseCountForTest)
        assertTrue(controller.isFocusActiveForTest)
        assertTrue(controller.isNoisyReceiverRegisteredForTest)

        // Releasing the noisy-listening lease unregisters the receiver but keeps OS focus active.
        lease2!!.release()
        assertEquals(0, abandonCount.get())
        assertEquals(1, controller.activeLeaseCountForTest)
        assertTrue(controller.isFocusActiveForTest)
        assertFalse(controller.isNoisyReceiverRegisteredForTest)

        // Idempotent second release on lease2 must not disturb lease1.
        lease2.release()
        assertEquals(0, abandonCount.get())
        assertEquals(1, controller.activeLeaseCountForTest)
        assertTrue(controller.isFocusActiveForTest)

        // Releasing the final lease abandons OS focus once.
        lease1!!.release()
        assertEquals(1, abandonCount.get())
        assertEquals(0, controller.activeLeaseCountForTest)
        assertFalse(controller.isFocusActiveForTest)
        assertFalse(controller.isNoisyReceiverRegisteredForTest)

        // Repeated release and destroy after 1 -> 0 do not double-abandon.
        lease1.release()
        controller.destroy()
        assertEquals(1, abandonCount.get())
        assertTrue(owner1Losses.isEmpty())
        assertTrue(owner2Losses.isEmpty())
    }

    @Test
    fun duplexMicAndAudioPlayerShareFocusAndSurvivePlaybackCompletion() {
        val activity = Robolectric.buildActivity(Activity::class.java).create().get()
        Shadows.shadowOf(app).grantPermissions(Manifest.permission.RECORD_AUDIO)

        val requestCount = AtomicInteger(0)
        val abandonCount = AtomicInteger(0)
        val focusController = AndroidAudioFocusController(
            context = app,
            mainHandler = Handler(Looper.getMainLooper()),
            backend = object : AndroidAudioFocusController.FocusBackend {
                override fun requestFocus(
                    attributes: AudioAttributes,
                    focusGain: Int,
                    listener: AudioManager.OnAudioFocusChangeListener,
                ): Boolean {
                    requestCount.incrementAndGet()
                    return true
                }

                override fun abandonFocus() {
                    abandonCount.incrementAndGet()
                }
            },
        )

        val mic = AndroidMicCapture(
            activity = activity,
            requestAudioPermission = {},
            onPcmChunk = {},
            audioFocusController = focusController,
            minBufferSizeProvider = { 4096 },
            recorderFactory = { _, _ ->
                object : AndroidMicCapture.RecorderHandle {
                    override val isInitialized: Boolean = true
                    override fun startRecording() {}
                    override fun read(buffer: ByteArray, offset: Int, size: Int): Int {
                        try {
                            Thread.sleep(20)
                        } catch (_: InterruptedException) {
                            return 0
                        }
                        return 0
                    }

                    override fun stop() {}
                    override fun release() {}
                }
            },
        )

        val createdPlayers = mutableListOf<FakePlayer>()
        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = Executor { it.run() },
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = {},
            playerFactory = { FakePlayer().also { createdPlayers.add(it) } },
            audioFocusController = focusController,
        )

        val micRes = RecordingChannelResult()
        mic.start(micRes)
        assertEquals(listOf(true), micRes.successes)
        assertEquals(1, requestCount.get())
        assertTrue(focusController.isFocusActiveForTest)
        assertTrue(focusController.isNoisyReceiverRegisteredForTest)
        assertEquals(1, focusController.activeLeaseCountForTest)

        // Start WAV playback while mic capture is active.
        val wavRes = RecordingChannelResult()
        player.playWavBytes(byteArrayOf(1, 2, 3, 4), waitForCompletion = true, result = wavRes)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, requestCount.get())
        assertEquals(2, focusController.activeLeaseCountForTest)
        assertEquals(1, createdPlayers.size)
        createdPlayers.first().firePrepared()
        assertEquals(1, createdPlayers.first().startCount)

        // Finishing WAV playback releases only the player's lease; mic keeps focus and noisy receiver.
        createdPlayers.first().fireCompletion()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf(true), wavRes.successes)
        assertEquals(0, abandonCount.get())
        assertEquals(1, focusController.activeLeaseCountForTest)
        assertTrue(focusController.isFocusActiveForTest)
        assertTrue(focusController.isNoisyReceiverRegisteredForTest)

        // Stopping mic capture transitions 1 -> 0 and abandons OS focus once.
        mic.stop()
        assertEquals(1, abandonCount.get())
        assertEquals(0, focusController.activeLeaseCountForTest)
        assertFalse(focusController.isFocusActiveForTest)
        assertFalse(focusController.isNoisyReceiverRegisteredForTest)

        player.destroy()
        mic.destroy()
    }

    @Test
    fun focusLossFansOutToAllActiveDuplexOwnersAndAbandonsOnce() {
        val activity = Robolectric.buildActivity(Activity::class.java).create().get()
        Shadows.shadowOf(app).grantPermissions(Manifest.permission.RECORD_AUDIO)

        val requestCount = AtomicInteger(0)
        val abandonCount = AtomicInteger(0)
        val focusController = AndroidAudioFocusController(
            context = app,
            mainHandler = Handler(Looper.getMainLooper()),
            backend = object : AndroidAudioFocusController.FocusBackend {
                override fun requestFocus(
                    attributes: AudioAttributes,
                    focusGain: Int,
                    listener: AudioManager.OnAudioFocusChangeListener,
                ): Boolean {
                    requestCount.incrementAndGet()
                    return true
                }

                override fun abandonFocus() {
                    abandonCount.incrementAndGet()
                }
            },
        )

        val micErrors = mutableListOf<String>()
        val recorderReleases = AtomicInteger(0)
        val mic = AndroidMicCapture(
            activity = activity,
            requestAudioPermission = {},
            onPcmChunk = {},
            audioFocusController = focusController,
            onCaptureError = { code, _ -> micErrors.add(code) },
            minBufferSizeProvider = { 4096 },
            recorderFactory = { _, _ ->
                object : AndroidMicCapture.RecorderHandle {
                    override val isInitialized: Boolean = true
                    override fun startRecording() {}
                    override fun read(buffer: ByteArray, offset: Int, size: Int): Int {
                        try {
                            Thread.sleep(20)
                        } catch (_: InterruptedException) {
                            return 0
                        }
                        return 0
                    }

                    override fun stop() {}
                    override fun release() {
                        recorderReleases.incrementAndGet()
                    }
                }
            },
        )

        val createdPlayers = mutableListOf<FakePlayer>()
        val playerFailCount = AtomicInteger(0)
        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = Executor { it.run() },
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = { playerFailCount.incrementAndGet() },
            playerFactory = { FakePlayer().also { createdPlayers.add(it) } },
            audioFocusController = focusController,
        )

        val scenarios = listOf(
            Triple(
                { focusController.simulateFocusChangeForTest(AudioManager.AUDIOFOCUS_LOSS) },
                "android_mic_focus_lost",
                "android_audio_focus_lost",
            ),
            Triple(
                { focusController.simulateFocusChangeForTest(AudioManager.AUDIOFOCUS_LOSS_TRANSIENT) },
                "android_mic_focus_lost",
                "android_audio_focus_lost",
            ),
            Triple(
                { focusController.simulateBecomingNoisyForTest() },
                "android_mic_becoming_noisy",
                "android_audio_becoming_noisy",
            ),
        )

        scenarios.forEachIndexed { idx, (triggerLoss, expectedMicCode, expectedAudioCode) ->
            val micRes = RecordingChannelResult()
            mic.start(micRes)
            assertEquals(listOf(true), micRes.successes)

            val wavRes = RecordingChannelResult()
            player.playWavBytes(byteArrayOf(9, 8, 7, 6), waitForCompletion = true, result = wavRes)
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            createdPlayers.last().firePrepared()
            assertEquals(idx + 1, requestCount.get())
            assertEquals(2, focusController.activeLeaseCountForTest)

            triggerLoss()
            Shadows.shadowOf(Looper.getMainLooper()).idle()

            assertEquals(expectedMicCode, micErrors.last())
            assertTrue(wavRes.errors.any { it.contains(expectedAudioCode) })
            assertEquals(idx + 1, playerFailCount.get())
            assertTrue(recorderReleases.get() >= idx + 1)
            assertTrue(createdPlayers.last().releaseCount >= 1)
            assertEquals(0, focusController.activeLeaseCountForTest)
            assertFalse(focusController.isFocusActiveForTest)
            assertFalse(focusController.isNoisyReceiverRegisteredForTest)
            assertEquals(idx + 1, abandonCount.get())
            assertTrue(tempAudioFiles().isEmpty())
        }

        player.destroy()
        mic.destroy()
    }

    @Test
    fun audioPlayerFailsCleanlyOnFocusDenialAndStopsOnBecomingNoisy() {
        val allowFocus = AtomicBoolean(false)
        val focusBackend = object : AndroidAudioFocusController.FocusBackend {
            override fun requestFocus(
                attributes: AudioAttributes,
                focusGain: Int,
                listener: AudioManager.OnAudioFocusChangeListener,
            ): Boolean = allowFocus.get()

            override fun abandonFocus() {}
        }
        val focusController = AndroidAudioFocusController(
            context = app,
            mainHandler = Handler(Looper.getMainLooper()),
            backend = focusBackend,
        )
        val created = mutableListOf<FakePlayer>()
        val failCount = AtomicInteger(0)
        val player = AndroidAudioPlayer(
            cacheDirProvider = { app.cacheDir },
            ioExecutor = Executor { it.run() },
            mainHandler = Handler(Looper.getMainLooper()),
            onPlaybackFailed = { failCount.incrementAndGet() },
            playerFactory = { FakePlayer().also { created.add(it) } },
            audioFocusController = focusController,
        )

        val deniedRes = RecordingChannelResult()
        player.playWavBytes(byteArrayOf(1, 2, 3, 4), waitForCompletion = true, result = deniedRes)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertTrue(deniedRes.errors.any { it.contains("android_audio_focus_denied") && it.contains("Audio playback failed:") })
        assertEquals(0, created.size)
        assertTrue(tempAudioFiles().isEmpty())

        // Now allow focus, start playback, and trigger headset disconnect (becoming noisy).
        allowFocus.set(true)
        val okRes = RecordingChannelResult()
        player.playWavBytes(byteArrayOf(5, 6, 7, 8), waitForCompletion = true, result = okRes)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, created.size)
        created.first().firePrepared()
        assertEquals(1, created.first().startCount)
        assertTrue(focusController.isFocusActiveForTest)

        focusController.simulateBecomingNoisyForTest()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(1, failCount.get())
        assertTrue(okRes.errors.any { it.contains("android_audio_becoming_noisy") })
        assertTrue(created.first().releaseCount >= 1)
        assertFalse(focusController.isFocusActiveForTest)
        assertTrue(tempAudioFiles().isEmpty())
    }

    @Test
    fun micCaptureSerializesConcurrentStartAndPropagatesReadErrors() {
        val activity = Robolectric.buildActivity(Activity::class.java).create().get()
        Shadows.shadowOf(app).grantPermissions(Manifest.permission.RECORD_AUDIO)

        val chunks = mutableListOf<ByteArray>()
        val errors = mutableListOf<Pair<String, String>>()
        val readLatch = CountDownLatch(1)
        val recorderCreates = AtomicInteger(0)
        val releaseCount = AtomicInteger(0)
        val focusController = AndroidAudioFocusController(
            context = app,
            mainHandler = Handler(Looper.getMainLooper()),
            backend = object : AndroidAudioFocusController.FocusBackend {
                override fun requestFocus(
                    attributes: AudioAttributes,
                    focusGain: Int,
                    listener: AudioManager.OnAudioFocusChangeListener,
                ): Boolean = true

                override fun abandonFocus() {}
            },
        )

        val capture = AndroidMicCapture(
            activity = activity,
            requestAudioPermission = {},
            onPcmChunk = { chunks.add(it) },
            audioFocusController = focusController,
            onCaptureError = { code, msg -> errors.add(code to msg) },
            minBufferSizeProvider = { 4096 },
            recorderFactory = { _, _ ->
                recorderCreates.incrementAndGet()
                object : AndroidMicCapture.RecorderHandle {
                    private var calls = 0
                    override val isInitialized: Boolean = true
                    override fun startRecording() {}
                    override fun read(buffer: ByteArray, offset: Int, size: Int): Int {
                        calls++
                        return if (calls == 1) {
                            buffer[offset] = 7
                            buffer[offset + 1] = 8
                            readLatch.countDown()
                            2
                        } else {
                            AudioRecord.ERROR_DEAD_OBJECT
                        }
                    }

                    override fun stop() {}
                    override fun release() {
                        releaseCount.incrementAndGet()
                    }
                }
            },
        )

        val res1 = RecordingChannelResult()
        val res2 = RecordingChannelResult()
        capture.start(res1)
        capture.start(res2)
        assertTrue(readLatch.await(3, TimeUnit.SECONDS))
        Thread.sleep(100)
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        assertEquals(listOf(true), res1.successes)
        assertEquals(listOf(true), res2.successes)
        assertEquals(2, recorderCreates.get())
        assertTrue("Expected at least one PCM chunk", chunks.isNotEmpty())
        assertTrue(chunks.first().contentEquals(byteArrayOf(7, 8)))
        assertTrue("Expected read error to be reported", errors.any { it.first == "android_mic_read_error" })
        assertTrue(errors.first().second.contains("Microphone capture stopped:"))
        assertTrue("Both recorders must be released cleanly", releaseCount.get() >= 2)
        assertFalse(focusController.isFocusActiveForTest)
        capture.destroy()
    }

    @Test
    fun filePickerHostResolvesMimeTypesAndPersistsHandoffsAcrossBundle() {
        assertEquals("image/*", AndroidFilePickerHost.resolvePickMimeType("*.png;*.jpg;*.webp"))
        assertEquals("*/*", AndroidFilePickerHost.resolvePickMimeType("*.png;*.pdf"))
        assertEquals("*/*", AndroidFilePickerHost.resolvePickMimeType(""))

        assertEquals("text/markdown", AndroidFilePickerHost.resolveSaveMimeType("notes.md", ""))
        assertEquals("application/zip", AndroidFilePickerHost.resolveSaveMimeType("bundle", "*.zip"))
        assertEquals("application/octet-stream", AndroidFilePickerHost.resolveSaveMimeType("blob.xyz", ""))

        val activity = Robolectric.buildActivity(Activity::class.java).create().get()
        val coordinator = AndroidLifecycleCoordinator()
        val host1 = AndroidFilePickerHost(activity, coordinator) { _, _ -> }
        host1.deliverPickerResult(null, AndroidHostContract.PICKER_KIND_FILE, "/tmp/demo.txt")

        val saved = Bundle()
        host1.saveInstanceState(saved)

        val host2 = AndroidFilePickerHost(activity, coordinator) { _, _ -> }
        host2.restorePendingState(saved)
        val drained = host2.consumePendingHandoffs()
        assertEquals(1, drained.size)
        assertEquals(AndroidHostContract.HANDOFF_KIND_PICKER_RESULT, drained.first()[AndroidHostContract.HANDOFF_KEY_KIND])
        coordinator.destroy()
    }

    @Test
    fun httpBridgeCallCancelsAllTrackedSocketsAndRejectsInvalidFraming() {
        val call = AndroidHttpBridge.createCall()
        val closed1 = AtomicBoolean(false)
        val closed2 = AtomicBoolean(false)
        val closed3 = AtomicBoolean(false)
        val sock1 = object : Socket() {
            override fun close() { closed1.set(true) }
        }
        val sock2 = object : Socket() {
            override fun close() { closed2.set(true) }
        }
        val sock3 = object : Socket() {
            override fun close() { closed3.set(true) }
        }
        assertTrue(call.attachSocket(sock1))
        assertTrue(call.attachSocket(sock2))
        assertEquals(2, call.attachedSocketCountForTest())
        call.cancel()
        assertTrue(closed1.get())
        assertTrue(closed2.get())
        assertEquals(0, call.attachedSocketCountForTest())
        // Tracking a socket after cancel must close it immediately.
        assertFalse(call.attachSocket(sock3))
        assertTrue(closed3.get())

        // Unsupported scheme fails fast with structured message.
        val schemeCall = AndroidHttpBridge.createCall()
        try {
            AndroidHttpBridge.openConnection(
                call = schemeCall,
                method = "GET",
                rawUrl = "ftp://127.0.0.1/file",
                headerNames = emptyArray(),
                headerValues = emptyArray(),
                body = ByteArray(0),
                connectTimeoutMs = 1_000,
                readTimeoutMs = 1_000,
                proxyHost = "",
                proxyPort = 0,
                pinnedIp = "",
            )
            fail("Expected IOException for unsupported scheme")
        } catch (err: IOException) {
            assertTrue(err.message.orEmpty().contains("Unsupported URL scheme"))
        }

        // Negative Content-Length must be rejected cleanly.
        val executor = Executors.newSingleThreadExecutor()
        ServerSocket(0, 4, InetAddress.getLoopbackAddress()).use { server ->
            val serverError = AtomicReference<Throwable?>()
            executor.submit {
                try {
                    server.accept().use { client ->
                        val resp = "HTTP/1.1 200 OK\r\nContent-Length: -5\r\n\r\n"
                        client.getOutputStream().write(resp.toByteArray(StandardCharsets.US_ASCII))
                        client.getOutputStream().flush()
                    }
                } catch (err: Throwable) {
                    serverError.set(err)
                }
            }
            val badLenCall = AndroidHttpBridge.createCall()
            try {
                AndroidHttpBridge.openConnection(
                    call = badLenCall,
                    method = "GET",
                    rawUrl = "http://127.0.0.1:${server.localPort}/neg-len",
                    headerNames = emptyArray(),
                    headerValues = emptyArray(),
                    body = ByteArray(0),
                    connectTimeoutMs = 2_000,
                    readTimeoutMs = 2_000,
                    proxyHost = "",
                    proxyPort = 0,
                    pinnedIp = "",
                )
                fail("Expected IOException for negative Content-Length")
            } catch (err: IOException) {
                assertTrue(err.message.orEmpty().contains("Content-Length"))
            }
        }
        executor.shutdownNow()
    }

    private fun tempAudioFiles() = app.cacheDir.listFiles { f ->
        f.name.startsWith("bistre_audio_")
    }?.toList().orEmpty()

    private class FakePlayer : AndroidAudioPlayer.PlayerHandle {
        private var onPrepared: (() -> Unit)? = null
        private var onCompletion: (() -> Unit)? = null
        private var onError: ((Int, Int) -> Unit)? = null
        var startCount = 0
        var releaseCount = 0
        override fun setDataSource(path: String) {}
        override fun setOnPreparedListener(listener: () -> Unit) { onPrepared = listener }
        override fun setOnCompletionListener(listener: () -> Unit) { onCompletion = listener }
        override fun setOnErrorListener(listener: (what: Int, extra: Int) -> Unit) { onError = listener }
        override fun prepareAsync() {}
        override fun start() { startCount++ }
        override fun release() { releaseCount++ }
        fun firePrepared() { onPrepared?.invoke() }
        fun fireCompletion() { onCompletion?.invoke() }
        fun fireError(what: Int, extra: Int) { onError?.invoke(what, extra) }
    }

    private class RecordingChannelResult : MethodChannel.Result {
        val successes = mutableListOf<Any?>()
        val errors = mutableListOf<String>()
        override fun success(result: Any?) { successes.add(result) }
        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            errors.add("$errorCode:${errorMessage.orEmpty()}")
        }
        override fun notImplemented() {}
    }
}
