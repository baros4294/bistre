package dev.bistre.bistre_app

import android.app.Activity
import android.app.Application
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Bundle
import android.os.Handler
import android.os.Looper
import android.provider.Settings
import androidx.test.core.app.ApplicationProvider
import io.flutter.FlutterInjector
import io.flutter.embedding.android.FlutterActivity
import io.flutter.embedding.engine.FlutterEngine
import io.flutter.embedding.engine.FlutterJNI
import io.flutter.embedding.engine.loader.FlutterLoader
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.FlutterException
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.android.controller.ActivityController
import org.robolectric.annotation.Config
import java.io.File
import java.nio.ByteBuffer
import java.util.concurrent.Callable
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.CountDownLatch
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicInteger
import java.util.concurrent.atomic.AtomicReference
import javax.crypto.KeyGenerator
import javax.crypto.SecretKey

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class MainActivityTest {
    private lateinit var app: Application
    private var controller: ActivityController<MainActivity>? = null

    @Before
    fun setUp() {
        app = ApplicationProvider.getApplicationContext()
        FlutterInjector.reset()
        val fakeJni = NoOpFlutterJNI()
        FlutterInjector.setInstance(
            FlutterInjector.Builder()
                .setFlutterJNIFactory(
                    object : FlutterJNI.Factory() {
                        override fun provideFlutterJNI(): FlutterJNI = fakeJni
                    },
                )
                .setFlutterLoader(NoOpFlutterLoader(fakeJni))
                .build(),
        )
        MainActivity.resetTlsVerifierStateForTest()
        MainActivity.setActivePowerChannelForTest(null)
        VaultKeyStore.backendOverride = null
        BistrePhoneUseService.instance = null
        File(app.noBackupFilesDir, VaultKeyStore.WRAPPED_FILE).delete()
    }

    @After
    fun tearDown() {
        runCatching { controller?.destroy() }
        controller = null
        MainActivity.resetTlsVerifierStateForTest()
        MainActivity.setActivePowerChannelForTest(null)
        VaultKeyStore.backendOverride = null
        BistrePhoneUseService.instance = null
        FlutterInjector.reset()
    }

    private fun createActivityWithChannels(): Pair<MainActivity, FakeBinaryMessenger> {
        MainActivity.tlsVerifierInitHook = { true }
        VaultKeyStore.backendOverride = InMemoryAesKeyBackend()
        val ctrl = Robolectric.buildActivity(MainActivity::class.java).create()
        controller = ctrl
        val activity = ctrl.get()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        val messenger = FakeBinaryMessenger()
        activity.registerMethodChannels(messenger)
        return activity to messenger
    }

    @Test
    fun powerGuardChannelDispatchesStateServiceMemorySettingsAndEvents() {
        val (activity, messenger) = createActivityWithChannels()

        val initialState = messenger.invokeSync("dev.bistre.app/power_guard", "getPowerState") as Map<*, *>
        assertTrue(initialState.containsKey("fgsActive"))
        assertTrue(initialState.containsKey("batteryUnrestricted"))
        assertTrue(initialState.containsKey("backgroundRestricted"))
        assertTrue(initialState.containsKey("notificationsEnabled"))
        assertTrue(initialState.containsKey("standbyBucket"))

        val started = messenger.invokeSync(
            "dev.bistre.app/power_guard",
            "startAgentService",
            mapOf(
                "activeCount" to 2,
                "summary" to "Working",
                "holdLocks" to false,
                "keepReady" to true,
            ),
        ) as Map<*, *>
        assertEquals(true, started["started"])

        val stopped = messenger.invokeSync("dev.bistre.app/power_guard", "stopAgentService") as Map<*, *>
        assertTrue(stopped.containsKey("fgsActive"))

        val memInfo = messenger.invokeSync("dev.bistre.app/power_guard", "getMemoryInfo") as Map<*, *>
        assertTrue(memInfo.containsKey("lowRamDevice"))
        assertTrue(memInfo.containsKey("totalBytes"))

        val batteryState = messenger.invokeSync(
            "dev.bistre.app/power_guard",
            "requestIgnoreBatteryOptimizations",
        ) as Map<*, *>
        assertTrue(batteryState.containsKey("batteryUnrestricted"))
        val batteryIntent = Shadows.shadowOf(activity).nextStartedActivity
        assertNotNull(batteryIntent)
        assertEquals(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS, batteryIntent.action)

        val opened = messenger.invokeSync("dev.bistre.app/power_guard", "openAppSettings")
        assertEquals(true, opened)
        val settingsIntent = Shadows.shadowOf(activity).nextStartedActivity
        assertNotNull(settingsIntent)
        assertEquals(Settings.ACTION_APPLICATION_DETAILS_SETTINGS, settingsIntent.action)

        assertTrue(MainActivity.emitPowerEvent("resume"))
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertTrue(
            messenger.outgoingCalls.any { (ch, call) ->
                ch == "dev.bistre.app/power_guard" &&
                    call.method == "onPowerEvent" &&
                    (call.arguments as? Map<*, *>)?.get("event") == "resume"
            },
        )

        assertEquals(ChannelOutcome.NotImplemented, messenger.invoke("dev.bistre.app/power_guard", "unknownMethod"))
    }

    @Test
    fun vaultKeyChannelReturnsDataKeyAndPropagatesTlsVerifierFailure() {
        val (_, messenger) = createActivityWithChannels()

        val keyOutcome = messenger.invokeAsync("dev.bistre.app/vault_key", "obtainDataKey")
        assertTrue("Expected success, got $keyOutcome", keyOutcome is ChannelOutcome.Success)
        val keyBytes = (keyOutcome as ChannelOutcome.Success).value as ByteArray
        assertEquals(VaultKeyStore.DATA_KEY_LEN, keyBytes.size)
        assertFalse("obtainDataKey must not initialize TLS verifier", MainActivity.isTlsVerifierInitializedForTest)

        // Reset TLS verifier to fail-closed and verify structured error propagation on lazy TLS init.
        MainActivity.resetTlsVerifierStateForTest()
        MainActivity.tlsVerifierInitHook = { false }
        val errOutcome = messenger.invokeAsync("dev.bistre.app/vault_key", "ensureTlsVerifierInitialized")
        assertTrue("Expected error, got $errOutcome", errOutcome is ChannelOutcome.Error)
        val err = errOutcome as ChannelOutcome.Error
        assertEquals("tls_verifier_init_failed", err.code)
        assertFalse(MainActivity.isTlsVerifierInitializedForTest)

        MainActivity.tlsVerifierInitHook = { true }
        val okOutcome = messenger.invokeAsync("dev.bistre.app/vault_key", "ensureTlsVerifierInitialized")
        assertEquals(ChannelOutcome.Success(true), okOutcome)
        assertTrue(MainActivity.isTlsVerifierInitializedForTest)

        assertEquals(ChannelOutcome.NotImplemented, messenger.invoke("dev.bistre.app/vault_key", "unknown"))
    }

    @Test
    fun onCreateDefersNativeLibAndVaultKeyUntilFlutterUiDisplayedAndSkipsKeystoreOnCleanInstall() {
        val nativeLoadCalls = AtomicInteger(0)
        val tlsInitCalls = AtomicInteger(0)
        val profileInstallCalls = AtomicInteger(0)
        val kekCalls = AtomicInteger(0)
        val delegateBackend = InMemoryAesKeyBackend()
        MainActivity.nativeLibLoadHook = {
            nativeLoadCalls.incrementAndGet()
        }
        MainActivity.tlsVerifierInitHook = {
            tlsInitCalls.incrementAndGet()
            true
        }
        MainActivity.profileInstallHook = {
            profileInstallCalls.incrementAndGet()
        }
        VaultKeyStore.backendOverride = object : VaultKeyStore.KeyBackend {
            override fun loadOrCreateKek(): SecretKey {
                kekCalls.incrementAndGet()
                return delegateBackend.loadOrCreateKek()
            }

            override fun deleteKek() = delegateBackend.deleteKek()
            override fun wrap(kek: SecretKey, dataKey: ByteArray): ByteArray = delegateBackend.wrap(kek, dataKey)
            override fun unwrap(kek: SecretKey, stored: ByteArray): ByteArray = delegateBackend.unwrap(kek, stored)
        }
        val wrappedFile = File(app.noBackupFilesDir, VaultKeyStore.WRAPPED_FILE)
        val pickedDir = File(app.cacheDir, SharedFiles.SAF_PICKED_DIR).apply { mkdirs() }
        val staleFile = File(pickedDir, "stale.tmp").apply {
            writeText("stale")
            setLastModified(1_000L)
        }

        val ctrl = Robolectric.buildActivity(MainActivity::class.java).create()
        controller = ctrl
        val activity = ctrl.get()
        val messenger = FakeBinaryMessenger()
        activity.registerMethodChannels(messenger)

        // Zero pre-frame native library load or Keystore IPC in onCreate.
        assertEquals("Native library must not load in onCreate", 0, nativeLoadCalls.get())
        assertEquals("VaultKeyStore must not run in onCreate", 0, kekCalls.get())
        assertFalse("Wrapped vault file must not be created in onCreate", wrappedFile.exists())
        assertEquals("TLS verifier must not init in onCreate", 0, tlsInitCalls.get())
        assertEquals("Baseline profile write must not run in onCreate", 0, profileInstallCalls.get())
        assertTrue("Stale cache must not be pruned in onCreate", staleFile.exists())
        assertFalse("Audio player must stay lazy during onCreate", activity.isAudioPlayerInitializedForTest)
        assertFalse("Power bridge must stay lazy during onCreate", activity.isPowerBridgeInitializedForTest)
        assertFalse("File picker host must stay lazy during clean onCreate", activity.isFilePickerHostInitializedForTest)

        // Single direct handoff on onFlutterUiDisplayed (second call is idempotent).
        activity.onFlutterUiDisplayed()
        activity.onFlutterUiDisplayed()

        val deadlineNs = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
        while (messenger.outgoingCalls.none { (ch, call) ->
                ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                    call.method == AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED
            }
        ) {
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            if (System.nanoTime() > deadlineNs) {
                throw AssertionError("Timed out waiting for post-display bootstrap callback")
            }
            Thread.sleep(10)
        }

        val displayCalls = messenger.outgoingCalls.filter { (ch, call) ->
            ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                call.method == AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED
        }
        assertEquals("onFlutterUiDisplayed callback must be emitted once to Dart", 1, displayCalls.size)
        assertEquals("Native library must load once after onFlutterUiDisplayed", 1, nativeLoadCalls.get())
        assertEquals("Clean install must skip AndroidKeyStore Binder IPC on startup", 0, kekCalls.get())
        assertFalse("Clean install must not create wrapped vault key on startup", wrappedFile.exists())
        @Suppress("UNCHECKED_CAST")
        val payload = displayCalls[0].second.arguments as? Map<String, Any?>
        assertNotNull("onFlutterUiDisplayed must carry bootstrap payload", payload)
        assertEquals(
            File(app.filesDir, "bistre_data").absolutePath,
            payload!![AndroidHostContract.BOOTSTRAP_KEY_DATA_DIR],
        )
        assertNull(
            "Clean install payload must omit vaultKey until first secret write",
            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_KEY],
        )
        assertEquals("TLS verifier must stay uninitialized after onFlutterUiDisplayed", 0, tlsInitCalls.get())

        // Deferred maintenance (baseline profile + cache pruning) still waits for main looper idle.
        Shadows.shadowOf(Looper.getMainLooper()).idleFor(100, TimeUnit.MILLISECONDS)
        val maintenanceDeadlineNs = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
        while ((profileInstallCalls.get() < 1 || staleFile.exists()) &&
            System.nanoTime() < maintenanceDeadlineNs
        ) {
            Thread.sleep(10)
        }
        assertEquals("Baseline profile write must run once after display", 1, profileInstallCalls.get())
        assertFalse("Stale cache must be pruned after display", staleFile.exists())

        // First secret write explicitly calls obtainDataKey, creating and persisting the wrapped key.
        val keyOutcome = messenger.invokeAsync("dev.bistre.app/vault_key", "obtainDataKey")
        assertTrue("Expected vault key success on explicit write, got $keyOutcome", keyOutcome is ChannelOutcome.Success)
        val keyBytes = (keyOutcome as ChannelOutcome.Success).value as ByteArray
        assertEquals(VaultKeyStore.DATA_KEY_LEN, keyBytes.size)
        assertTrue("Explicit obtainDataKey must persist wrapped vault key", wrappedFile.exists())
        assertEquals("obtainDataKey must not eagerly initialize TLS verifier", 0, tlsInitCalls.get())
    }

    @Test
    fun onFlutterUiDisplayedUnwrapsExistingVaultKeyAsynchronouslyWithoutBlocking() {
        val allowFinish = CountDownLatch(1)
        val loadStarted = CountDownLatch(1)
        val delegateBackend = InMemoryAesKeyBackend()
        VaultKeyStore.backendOverride = delegateBackend
        // Seed an existing wrapped vault key on disk before Activity creation.
        VaultKeyStore.obtainDataKey(app)
        assertTrue(File(app.noBackupFilesDir, VaultKeyStore.WRAPPED_FILE).exists())

        MainActivity.nativeLibLoadHook = {
            loadStarted.countDown()
            assertTrue("Expected release gate for post-display loadLibrary", allowFinish.await(3, TimeUnit.SECONDS))
        }

        val ctrl = Robolectric.buildActivity(MainActivity::class.java).create()
        controller = ctrl
        val activity = ctrl.get()
        val messenger = FakeBinaryMessenger()
        activity.registerMethodChannels(messenger)

        assertEquals("Native library must not start loading during onCreate", 1, loadStarted.count)

        // onFlutterUiDisplayed must return immediately without blocking on background I/O.
        activity.onFlutterUiDisplayed()
        assertTrue("Post-display native load must start on background executor", loadStarted.await(3, TimeUnit.SECONDS))
        assertEquals(
            "Bootstrap callback must not fire before post-display I/O finishes",
            0,
            messenger.outgoingCalls.count { (ch, call) ->
                ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                    call.method == AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED
            },
        )

        allowFinish.countDown()
        val deadlineNs = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
        while (messenger.outgoingCalls.none { (ch, call) ->
                ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                    call.method == AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED
            }
        ) {
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            if (System.nanoTime() > deadlineNs) {
                throw AssertionError("Timed out waiting for async bootstrap callback after post-display load")
            }
            Thread.sleep(10)
        }

        val displayCall = messenger.outgoingCalls.first { (ch, call) ->
            ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                call.method == AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED
        }
        @Suppress("UNCHECKED_CAST")
        val payload = displayCall.second.arguments as? Map<String, Any?>
        assertNotNull(payload)
        assertEquals(File(app.filesDir, "bistre_data").absolutePath, payload!![AndroidHostContract.BOOTSTRAP_KEY_DATA_DIR])
        val keyBytes = payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_KEY] as? ByteArray
        assertNotNull("Existing vault key must be unwrapped and delivered post-display", keyBytes)
        assertEquals(VaultKeyStore.DATA_KEY_LEN, keyBytes!!.size)
    }

    @Test
    fun onDestroyBeforeDisplayCancelsCleanlyAndSuppressesCallbacks() {
        val tlsInitCalls = AtomicInteger(0)
        val profileInstallCalls = AtomicInteger(0)
        MainActivity.nativeLibLoadHook = {}
        MainActivity.tlsVerifierInitHook = {
            tlsInitCalls.incrementAndGet()
            true
        }
        MainActivity.profileInstallHook = {
            profileInstallCalls.incrementAndGet()
        }
        VaultKeyStore.backendOverride = InMemoryAesKeyBackend()

        val ctrl = Robolectric.buildActivity(MainActivity::class.java).create()
        controller = ctrl
        val activity = ctrl.get()
        val messenger = FakeBinaryMessenger()
        activity.registerMethodChannels(messenger)

        ctrl.destroy()
        controller = null
        activity.onFlutterUiDisplayed()
        Shadows.shadowOf(Looper.getMainLooper()).idleFor(100, TimeUnit.MILLISECONDS)

        assertEquals(
            "Destroyed activity must not emit onFlutterUiDisplayed callback",
            0,
            messenger.outgoingCalls.count { (ch, call) ->
                ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                    call.method == AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED
            },
        )
        assertEquals("Destroyed activity must not init TLS verifier", 0, tlsInitCalls.get())
        assertEquals("Destroyed activity must not write baseline profile", 0, profileInstallCalls.get())
    }

    @Test
    fun backgroundTransitionRunsMirrorSyncOnceAndLauncherVectorLoads() {
        val (activity, _) = createActivityWithChannels()
        val ctrl = controller!!

        ctrl.pause()
        assertEquals("onPause must not schedule mirror sync", 0, activity.mirrorSyncScheduleCountForTest.get())

        ctrl.stop()
        assertEquals("onStop must schedule mirror sync once", 1, activity.mirrorSyncScheduleCountForTest.get())

        val launcherIcon = activity.resources.getDrawable(R.mipmap.ic_launcher, activity.theme)
        assertNotNull("Adaptive VectorDrawable ic_launcher must load", launcherIcon)
    }

    @Test
    fun obtainDataKeyAndFlutterUiDisplayedDoNotInitTlsVerifierUntilRequested() {
        val tlsInitCalls = AtomicInteger(0)
        MainActivity.tlsVerifierInitHook = {
            tlsInitCalls.incrementAndGet()
            true
        }
        VaultKeyStore.backendOverride = InMemoryAesKeyBackend()
        val ctrl = Robolectric.buildActivity(MainActivity::class.java).create()
        controller = ctrl
        val activity = ctrl.get()
        val messenger = FakeBinaryMessenger()
        activity.registerMethodChannels(messenger)

        val keyOutcome = messenger.invokeAsync("dev.bistre.app/vault_key", "obtainDataKey")
        assertTrue("Expected vault key success, got $keyOutcome", keyOutcome is ChannelOutcome.Success)
        assertEquals("obtainDataKey must not init TLS verifier", 0, tlsInitCalls.get())

        activity.onFlutterUiDisplayed()
        Shadows.shadowOf(Looper.getMainLooper()).idleFor(100, TimeUnit.MILLISECONDS)
        activity.lifecycleCoordinator.submitIo(Callable { true })?.get(3, TimeUnit.SECONDS)
        assertEquals("onFlutterUiDisplayed must not init TLS verifier", 0, tlsInitCalls.get())

        val tlsOutcome = messenger.invokeAsync("dev.bistre.app/vault_key", "ensureTlsVerifierInitialized")
        assertEquals(ChannelOutcome.Success(true), tlsOutcome)
        assertEquals("Lazy TLS verifier init must run once when requested", 1, tlsInitCalls.get())
    }

    @Test
    fun termuxAndPhoneUseChannelsDispatchStatusesPermissionsAndFallback() {
        val (activity, messenger) = createActivityWithChannels()

        val termuxStatus = messenger.invokeSync("dev.bistre.app/termux", "getStatus") as Map<*, *>
        assertEquals(false, termuxStatus["installed"])
        assertEquals(false, termuxStatus["permissionDeclared"])
        assertEquals(false, termuxStatus["permissionGranted"])
        assertNotNull(termuxStatus["setupCommand"])

        val permRes = messenger.invokeSync("dev.bistre.app/termux", "requestPermission") as Map<*, *>
        assertEquals(false, permRes["granted"])
        assertEquals("not_installed", permRes["status"])

        assertEquals(false, messenger.invokeSync("dev.bistre.app/termux", "openTermuxApp"))
        assertEquals(ChannelOutcome.NotImplemented, messenger.invoke("dev.bistre.app/termux", "unknown"))

        val a11yStatus = messenger.invokeSync("bistre/phone_use", "getAccessibilityStatus") as Map<*, *>
        assertEquals(false, a11yStatus["enabled"])
        assertEquals(false, a11yStatus["connected"])
        assertEquals(Build.VERSION.SDK_INT, a11yStatus["sdkInt"])

        assertEquals(true, messenger.invokeSync("bistre/phone_use", "openAccessibilitySettings"))
        val a11yIntent = Shadows.shadowOf(activity).nextStartedActivity
        assertNotNull(a11yIntent)
        assertEquals(Settings.ACTION_ACCESSIBILITY_SETTINGS, a11yIntent.action)

        val phoneUseRes = messenger.invokeSync(
            "bistre/phone_use",
            "phoneUse",
            mapOf("action" to "tap"),
        ) as Map<*, *>
        assertEquals(false, phoneUseRes["ok"])
        assertTrue((phoneUseRes["outputText"] as String).contains("Accessibility"))
        assertEquals(ChannelOutcome.NotImplemented, messenger.invoke("bistre/phone_use", "unknown"))
    }

    @Test
    fun hostChannelDispatchesLinksClipboardAudioControlsAndIncomingShares() {
        val (activity, messenger) = createActivityWithChannels()

        val clip = messenger.invokeSync("bistre/desktop_host", "clipboardAttachments") as Map<*, *>
        assertEquals(emptyList<String>(), clip["files"])

        assertEquals(
            false,
            messenger.invokeSync("bistre/desktop_host", "openWebLink", mapOf("url" to "javascript:alert(1)")),
        )
        assertEquals(
            false,
            messenger.invokeSync(
                "bistre/desktop_host",
                "openWebLink",
                mapOf("url" to "https://user:pass@example.com/secret"),
            ),
        )
        assertEquals(
            true,
            messenger.invokeSync("bistre/desktop_host", "openWebLink", mapOf("url" to "https://example.com")),
        )
        val webIntent = Shadows.shadowOf(activity).nextStartedActivity
        assertNotNull(webIntent)
        assertEquals(Intent.ACTION_VIEW, webIntent.action)

        assertEquals(
            false,
            messenger.invokeSync("bistre/desktop_host", "commitSavedFile", mapOf("path" to "/nonexistent")),
        )
        assertEquals(
            ChannelOutcome.Success(true),
            messenger.invokeAsync("bistre/desktop_host", "discardSavedFile", mapOf("path" to "")),
        )
        assertEquals(true, messenger.invokeSync("bistre/desktop_host", "stopMicCapture"))
        assertEquals(true, messenger.invokeSync("bistre/desktop_host", "stopVoiceDictation"))
        assertEquals(true, messenger.invokeSync("bistre/desktop_host", "stopAudioPlayback"))
        assertEquals(
            true,
            messenger.invokeSync("bistre/desktop_host", "speakTextAloud", mapOf("text" to "   ")),
        )
        assertEquals(
            false,
            messenger.invokeSync("bistre/desktop_host", "playWavBytes", mapOf("bytes" to ByteArray(0))),
        )
        assertEquals(ChannelOutcome.NotImplemented, messenger.invoke("bistre/desktop_host", "unknown"))

        val shareIntent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, "  shared note  ")
        }
        assertTrue(activity.handleIncomingShareIntent(shareIntent))
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertTrue(
            messenger.outgoingCalls.any { (ch, call) ->
                ch == "bistre/desktop_host" &&
                    call.method == "onSharedText" &&
                    call.arguments == "shared note"
            },
        )
    }

    @Test
    fun pickerHandoffsBufferBeforeAttachSurviveRecreationAndDrainOnce() {
        MainActivity.tlsVerifierInitHook = { true }
        VaultKeyStore.backendOverride = InMemoryAesKeyBackend()
        val firstCtrl = Robolectric.buildActivity(MainActivity::class.java).create()
        controller = firstCtrl
        val firstActivity = firstCtrl.get()
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        // No host channel attached yet: picker results must buffer in FIFO order.
        firstActivity.deliverPickerResult(null, AndroidHostContract.PICKER_KIND_FILE, "/cache/picked.md")
        firstActivity.deliverPickerResult(null, AndroidHostContract.PICKER_KIND_FOLDER, "/mirror/project")

        // Simulate OS activity recreation via onSaveInstanceState -> new MainActivity.onCreate.
        val savedState = Bundle()
        firstCtrl.saveInstanceState(savedState)
        firstCtrl.destroy()

        val recreatedCtrl = Robolectric.buildActivity(MainActivity::class.java).create(savedState)
        controller = recreatedCtrl
        val recreatedActivity = recreatedCtrl.get()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        val messenger = FakeBinaryMessenger()
        recreatedActivity.registerMethodChannels(messenger)

        @Suppress("UNCHECKED_CAST")
        val drained = messenger.invokeSync(
            AndroidHostContract.DESKTOP_HOST_CHANNEL,
            AndroidHostContract.METHOD_CONSUME_PENDING_HANDOFFS,
        ) as List<Map<String, Any?>>

        assertEquals(2, drained.size)
        assertEquals(AndroidHostContract.HANDOFF_KIND_PICKER_RESULT, drained[0][AndroidHostContract.HANDOFF_KEY_KIND])
        @Suppress("UNCHECKED_CAST")
        val firstPayload = drained[0][AndroidHostContract.HANDOFF_KEY_PAYLOAD] as Map<String, Any?>
        assertEquals(AndroidHostContract.PICKER_KIND_FILE, firstPayload[AndroidHostContract.PICKER_KEY_KIND])
        assertEquals("/cache/picked.md", firstPayload[AndroidHostContract.PICKER_KEY_PATH])

        assertEquals(AndroidHostContract.HANDOFF_KIND_PICKER_RESULT, drained[1][AndroidHostContract.HANDOFF_KEY_KIND])
        @Suppress("UNCHECKED_CAST")
        val secondPayload = drained[1][AndroidHostContract.HANDOFF_KEY_PAYLOAD] as Map<String, Any?>
        assertEquals(AndroidHostContract.PICKER_KIND_FOLDER, secondPayload[AndroidHostContract.PICKER_KEY_KIND])
        assertEquals("/mirror/project", secondPayload[AndroidHostContract.PICKER_KEY_PATH])

        // Second consume must be empty (atomic drain).
        @Suppress("UNCHECKED_CAST")
        val secondDrain = messenger.invokeSync(
            AndroidHostContract.DESKTOP_HOST_CHANNEL,
            AndroidHostContract.METHOD_CONSUME_PENDING_HANDOFFS,
        ) as List<*>
        assertTrue(secondDrain.isEmpty())
    }

    @Test
    fun mainActivityExtendsFlutterActivityDropsProcessLifecycleInitializerAndDispatchesActivityResults() {
        assertTrue(
            "MainActivity must extend FlutterActivity directly to avoid FragmentActivity cold-start overhead",
            FlutterActivity::class.java.isAssignableFrom(MainActivity::class.java),
        )
        assertEquals(FlutterActivity::class.java, MainActivity::class.java.superclass)

        val hasInitProvider = runCatching {
            app.packageManager.getProviderInfo(
                ComponentName(app, "androidx.startup.InitializationProvider"),
                PackageManager.GET_META_DATA,
            )
        }.isSuccess
        assertFalse(
            "androidx.startup.InitializationProvider must be removed from merged manifest",
            hasInitProvider,
        )

        val (activity, messenger) = createActivityWithChannels()
        assertFalse("Audio player must remain uninitialized until audio playback", activity.isAudioPlayerInitializedForTest)

        @Suppress("DEPRECATION")
        activity.onActivityResult(MainActivity.REQ_PLAY_VIDEO, Activity.RESULT_CANCELED, null)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertTrue(
            messenger.outgoingCalls.any { (ch, call) ->
                ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                    call.method == AndroidHostContract.CALLBACK_MEDIA_PLAYBACK_FAILED
            },
        )
    }

    @Test
    fun coldStartGuardsUseDefaultImpellerEarlyFlutterLoaderAndSkipPluginReflection() {
        assertTrue(
            "Application must be BistreApplication to pre-initialize FlutterLoader before MainActivity",
            app is BistreApplication,
        )
        val appInfo = app.packageManager.getApplicationInfo(
            app.packageName,
            PackageManager.GET_META_DATA,
        )
        val metaData = appInfo.metaData
        assertNotNull("Application manifest metadata must be present", metaData)
        assertFalse(
            "Deprecated EnableImpeller opt-out must not be declared; keep Impeller enabled",
            metaData!!.containsKey("io.flutter.embedding.android.EnableImpeller"),
        )
        assertFalse(
            "No-op ImpellerLazyShaderInitialization must not be declared in AndroidManifest.xml",
            metaData.containsKey("io.flutter.embedding.android.ImpellerLazyShaderInitialization"),
        )
        assertFalse(
            "MergedPlatformUIThread must not be overridden; keep Flutter's default merged platform/UI thread",
            metaData.containsKey("io.flutter.embedding.android.MergedPlatformUIThread"),
        )

        val initCalls = AtomicInteger(0)
        val fakeJni = NoOpFlutterJNI()
        val recordingLoader = object : NoOpFlutterLoader(fakeJni) {
            override fun startInitialization(applicationContext: Context) {
                initCalls.incrementAndGet()
            }
        }
        FlutterInjector.reset()
        FlutterInjector.setInstance(
            FlutterInjector.Builder()
                .setFlutterJNIFactory(
                    object : FlutterJNI.Factory() {
                        override fun provideFlutterJNI(): FlutterJNI = fakeJni
                    },
                )
                .setFlutterLoader(recordingLoader)
                .build(),
        )
        BistreApplication().onCreate()
        assertEquals(1, initCalls.get())

        val engine = FlutterEngine(app, recordingLoader, fakeJni, emptyArray(), false)
        // A bare MainActivity has a null FlutterActivity.delegate; FlutterActivity.configureFlutterEngine
        // would dereference delegate and invoke GeneratedPluginRegister.registerGeneratedPlugins.
        // Calling configureFlutterEngine directly proves MainActivity skips super/plugin reflection
        // while still wiring Bistre's method channels.
        val bareActivity = MainActivity()
        bareActivity.configureFlutterEngine(engine)
        assertNotNull(
            "MainActivity.configureFlutterEngine must register Bistre's host channel without super reflection",
            bareActivity.lifecycleCoordinator.channel(AndroidHostContract.DESKTOP_HOST_CHANNEL),
        )
        engine.destroy()
    }

    @Test
    fun waitForFirstFrameDisplayedHoldsBootstrapUntilOnFlutterUiDisplayed() {
        val (activity, messenger) = createActivityWithChannels()
        val pending = messenger.invokeDeferred(
            AndroidHostContract.DESKTOP_HOST_CHANNEL,
            AndroidHostContract.METHOD_WAIT_FOR_FIRST_FRAME_DISPLAYED,
        )
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertNull(
            "waitForFirstFrameDisplayed must stay pending until onFlutterUiDisplayed completes Frame 1",
            pending.get(),
        )

        activity.onFlutterUiDisplayed()
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(ChannelOutcome.Success(true), pending.get())

        val immediate = messenger.invokeSync(
            AndroidHostContract.DESKTOP_HOST_CHANNEL,
            AndroidHostContract.METHOD_WAIT_FOR_FIRST_FRAME_DISPLAYED,
        )
        assertEquals(true, immediate)
    }

    @Test
    fun waitForDeferredMaintenanceAndTrimHostMemoryCoordinateAfterProfileInstall() {
        val profileLatch = CountDownLatch(1)
        val profileStarted = CountDownLatch(1)
        MainActivity.profileInstallHook = {
            profileStarted.countDown()
            profileLatch.await(3, TimeUnit.SECONDS)
        }
        try {
            val (activity, messenger) = createActivityWithChannels()
            val pending = messenger.invokeDeferred(
                AndroidHostContract.DESKTOP_HOST_CHANNEL,
                AndroidHostContract.METHOD_WAIT_FOR_DEFERRED_MAINTENANCE,
            )
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            assertNull(pending.get())

            activity.onFlutterUiDisplayed()
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            assertTrue(profileStarted.await(3, TimeUnit.SECONDS))
            assertNull(
                "waitForDeferredMaintenance must stay pending until ProfileInstaller finishes",
                pending.get(),
            )

            profileLatch.countDown()
            val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
            while (pending.get() == null && System.nanoTime() < deadline) {
                Shadows.shadowOf(Looper.getMainLooper()).idle()
                Thread.sleep(10)
            }
            assertEquals(ChannelOutcome.Success(true), pending.get())

            val trimmed = messenger.invokeAsync(
                AndroidHostContract.DESKTOP_HOST_CHANNEL,
                AndroidHostContract.METHOD_TRIM_HOST_MEMORY,
            )
            assertEquals(ChannelOutcome.Success(true), trimmed)
            assertEquals(1, activity.hostMemoryTrimCountForTest.get())
        } finally {
            profileLatch.countDown()
            MainActivity.profileInstallHook = null
        }
    }

    @Test
    fun trimHostMemoryDrainsMainLooperIdleWithoutChoreographerAndRunsGc() {
        val (activity, messenger) = createActivityWithChannels()
        val events = CopyOnWriteArrayList<String>()
        activity.lowMemoryWarningHookForTest = { events.add("low_memory_warning") }
        activity.gcHookForTest = { events.add("gc") }

        val pending = messenger.invokeDeferred(
            AndroidHostContract.DESKTOP_HOST_CHANNEL,
            AndroidHostContract.METHOD_TRIM_HOST_MEMORY,
        )
        Handler(Looper.getMainLooper()).post { events.add("main_task_before_idle") }
        assertEquals(listOf("low_memory_warning"), events)
        assertNull(
            "trimHostMemory must wait for main-looper idle before running GC and replying",
            pending.get(),
        )

        val mainShadow = Shadows.shadowOf(Looper.getMainLooper())
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
        while (pending.get() == null && System.nanoTime() < deadline) {
            mainShadow.idle()
            Thread.sleep(10)
        }
        assertEquals(ChannelOutcome.Success(true), pending.get())
        assertEquals(
            listOf("low_memory_warning", "main_task_before_idle", "gc"),
            events,
        )
        assertEquals(
            "No Choreographer frame or leftover drain timeout should remain queued",
            java.time.Duration.ZERO,
            mainShadow.nextScheduledTaskTime,
        )
        assertEquals(1, activity.hostMemoryTrimCountForTest.get())
    }

    @Test
    fun onFlutterUiDisplayedOverlapsNativeLoadAndVaultUnwrapOnReturningUser() {
        val bothEntered = CountDownLatch(2)
        val delegateBackend = InMemoryAesKeyBackend()
        VaultKeyStore.backendOverride = delegateBackend
        VaultKeyStore.obtainDataKey(app)
        assertTrue(File(app.noBackupFilesDir, VaultKeyStore.WRAPPED_FILE).exists())

        VaultKeyStore.backendOverride = object : VaultKeyStore.KeyBackend {
            override fun loadOrCreateKek(): SecretKey {
                bothEntered.countDown()
                assertTrue("Vault unwrap must overlap with native library load", bothEntered.await(3, TimeUnit.SECONDS))
                return delegateBackend.loadOrCreateKek()
            }

            override fun deleteKek() = delegateBackend.deleteKek()
            override fun wrap(kek: SecretKey, dataKey: ByteArray): ByteArray = delegateBackend.wrap(kek, dataKey)
            override fun unwrap(kek: SecretKey, stored: ByteArray): ByteArray = delegateBackend.unwrap(kek, stored)
        }
        MainActivity.nativeLibLoadHook = {
            bothEntered.countDown()
            assertTrue("Native library load must overlap with vault unwrap", bothEntered.await(3, TimeUnit.SECONDS))
        }

        val ctrl = Robolectric.buildActivity(MainActivity::class.java).create()
        controller = ctrl
        val activity = ctrl.get()
        val messenger = FakeBinaryMessenger()
        activity.registerMethodChannels(messenger)

        activity.onFlutterUiDisplayed()
        assertTrue("Expected native load and vault unwrap to run concurrently", bothEntered.await(3, TimeUnit.SECONDS))

        val deadlineNs = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
        while (messenger.outgoingCalls.none { (ch, call) ->
                ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                    call.method == AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED
            }
        ) {
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            if (System.nanoTime() > deadlineNs) {
                throw AssertionError("Timed out waiting for parallel bootstrap callback")
            }
            Thread.sleep(10)
        }

        val displayCall = messenger.outgoingCalls.first { (ch, call) ->
            ch == AndroidHostContract.DESKTOP_HOST_CHANNEL &&
                call.method == AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED
        }
        @Suppress("UNCHECKED_CAST")
        val payload = displayCall.second.arguments as? Map<String, Any?>
        assertNotNull(payload)
        val keyBytes = payload!![AndroidHostContract.BOOTSTRAP_KEY_VAULT_KEY] as? ByteArray
        assertNotNull(keyBytes)
        assertEquals(VaultKeyStore.DATA_KEY_LEN, keyBytes!!.size)
    }

    private sealed interface ChannelOutcome {
        data class Success(val value: Any?) : ChannelOutcome
        data class Error(val code: String, val message: String?, val details: Any?) : ChannelOutcome
        data object NotImplemented : ChannelOutcome
    }

    private class FakeBinaryMessenger : BinaryMessenger {
        private val handlers = ConcurrentHashMap<String, BinaryMessenger.BinaryMessageHandler>()
        val outgoingCalls = CopyOnWriteArrayList<Pair<String, MethodCall>>()

        override fun send(channel: String, message: ByteBuffer?) {
            send(channel, message, null)
        }

        override fun send(channel: String, message: ByteBuffer?, callback: BinaryMessenger.BinaryReply?) {
            if (message != null) {
                val dup = message.duplicate()
                dup.rewind()
                outgoingCalls.add(channel to StandardMethodCodec.INSTANCE.decodeMethodCall(dup))
            }
            callback?.reply(null)
        }

        override fun setMessageHandler(channel: String, handler: BinaryMessenger.BinaryMessageHandler?) {
            if (handler == null) {
                handlers.remove(channel)
            } else {
                handlers[channel] = handler
            }
        }

        override fun setMessageHandler(
            channel: String,
            handler: BinaryMessenger.BinaryMessageHandler?,
            taskQueue: BinaryMessenger.TaskQueue?,
        ) {
            setMessageHandler(channel, handler)
        }

        fun invokeSync(channel: String, method: String, args: Any? = null): Any? {
            return when (val outcome = invoke(channel, method, args)) {
                is ChannelOutcome.Success -> outcome.value
                else -> throw AssertionError("Expected Success for $channel/$method, got $outcome")
            }
        }

        fun invoke(channel: String, method: String, args: Any? = null): ChannelOutcome {
            val handler = handlers[channel]
                ?: throw AssertionError("No handler registered for channel $channel")
            val encoded = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args))
            encoded.rewind()
            val ref = AtomicReference<ChannelOutcome>()
            handler.onMessage(encoded) { reply ->
                ref.set(decodeReply(reply))
            }
            return ref.get() ?: throw AssertionError("Handler for $channel/$method did not reply synchronously")
        }

        fun invokeDeferred(
            channel: String,
            method: String,
            args: Any? = null,
        ): AtomicReference<ChannelOutcome> {
            val handler = handlers[channel]
                ?: throw AssertionError("No handler registered for channel $channel")
            val encoded = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args))
            encoded.rewind()
            val ref = AtomicReference<ChannelOutcome>()
            handler.onMessage(encoded) { reply ->
                ref.set(decodeReply(reply))
            }
            return ref
        }

        fun invokeAsync(channel: String, method: String, args: Any? = null): ChannelOutcome {
            val handler = handlers[channel]
                ?: throw AssertionError("No handler registered for channel $channel")
            val encoded = StandardMethodCodec.INSTANCE.encodeMethodCall(MethodCall(method, args))
            encoded.rewind()
            val latch = CountDownLatch(1)
            val ref = AtomicReference<ChannelOutcome>()
            handler.onMessage(encoded) { reply ->
                ref.set(decodeReply(reply))
                latch.countDown()
            }
            val deadlineNs = System.nanoTime() + TimeUnit.SECONDS.toNanos(5)
            while (!latch.await(10, TimeUnit.MILLISECONDS)) {
                Shadows.shadowOf(Looper.getMainLooper()).idle()
                if (System.nanoTime() > deadlineNs) {
                    throw AssertionError("Timed out waiting for async reply from $channel/$method")
                }
            }
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            return ref.get()!!
        }

        private fun decodeReply(reply: ByteBuffer?): ChannelOutcome {
            if (reply == null) return ChannelOutcome.NotImplemented
            val dup = reply.duplicate()
            dup.rewind()
            return try {
                ChannelOutcome.Success(StandardMethodCodec.INSTANCE.decodeEnvelope(dup))
            } catch (e: FlutterException) {
                ChannelOutcome.Error(e.code, e.message, e.details)
            }
        }
    }

    private class InMemoryAesKeyBackend : VaultKeyStore.KeyBackend {
        private var key: SecretKey = generateLocalAesKey()

        override fun loadOrCreateKek(): SecretKey = key

        override fun deleteKek() {
            key = generateLocalAesKey()
        }

        override fun wrap(kek: SecretKey, dataKey: ByteArray): ByteArray =
            VaultKeyStore.wrapAesGcm(kek, dataKey)

        override fun unwrap(kek: SecretKey, stored: ByteArray): ByteArray =
            VaultKeyStore.unwrapAesGcm(kek, stored)

        private fun generateLocalAesKey(): SecretKey =
            KeyGenerator.getInstance("AES").apply { init(256) }.generateKey()
    }

    private class NoOpFlutterJNI : FlutterJNI() {
        private var attached = false

        override fun attachToNative() {
            attached = true
        }

        override fun detachFromNativeAndReleaseResources() {
            attached = false
        }

        override fun isAttached(): Boolean = attached

        override fun runBundleAndSnapshotFromLibrary(
            bundlePath: String,
            entrypointFunctionName: String?,
            pathToEntrypointFunction: String?,
            assetManager: android.content.res.AssetManager,
            entrypointArgs: List<String>?,
            engineId: Long,
        ) {}

        override fun setAsyncWaitForVsyncDelegate(delegate: AsyncWaitForVsyncDelegate?) {}

        override fun setRefreshRateFPS(refreshRateFPS: Float) {}

        override fun updateRefreshRate() {}

        override fun prefetchDefaultFontManager() {}

        override fun setSemanticsEnabled(enabled: Boolean) {}

        override fun setAccessibilityFeatures(flags: Int) {}

        override fun getIsSoftwareRenderingEnabled(): Boolean = false

        override fun dispatchEmptyPlatformMessage(channel: String, responseId: Int) {}

        override fun dispatchPlatformMessage(
            channel: String,
            message: ByteBuffer?,
            position: Int,
            responseId: Int,
        ) {}
    }

    private open class NoOpFlutterLoader(jni: FlutterJNI) :
        FlutterLoader(jni, Executors.newSingleThreadExecutor()) {
        override fun startInitialization(applicationContext: Context) {}

        override fun startInitialization(applicationContext: Context, settings: Settings) {}

        override fun ensureInitializationComplete(applicationContext: Context, args: Array<String>?) {}

        override fun ensureInitializationCompleteAsync(
            applicationContext: Context,
            args: Array<String>?,
            callbackHandler: Handler,
            callback: Runnable,
        ) {}

        override fun initialized(): Boolean = true

        override fun findAppBundlePath(): String = "flutter_assets"
    }
}
