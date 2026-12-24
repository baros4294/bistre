package dev.bistre.bistre_app

import android.Manifest
import android.app.Activity
import android.app.Application
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Bundle
import android.os.Looper
import androidx.test.core.app.ApplicationProvider
import androidx.work.ListenableWorker
import androidx.work.WorkManager
import androidx.work.testing.TestListenableWorkerBuilder
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import kotlinx.coroutines.runBlocking
import org.junit.After
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import java.lang.reflect.Proxy
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicLong
import java.util.concurrent.atomic.AtomicReference

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class TermuxServiceTest {
    private lateinit var app: Application
    private lateinit var origWalFlush: (Long) -> Boolean
    private lateinit var origCancelRuns: (Long) -> Int
    private lateinit var origRecoveryScheduler: (Context) -> Unit
    private lateinit var origTermuxSyncBack: (Context, SafWorkspaceMirror.TermuxStageSession) -> SafWorkspaceMirror.SyncReport

    @Before
    fun setUp() {
        app = ApplicationProvider.getApplicationContext()
        origWalFlush = BistreAgentService.walFlushHook
        origCancelRuns = BistreAgentService.cancelRunsHook
        origRecoveryScheduler = BistreAgentService.recoverySchedulerHook
        origTermuxSyncBack = TermuxBridge.syncBackFromTermuxHook
        MainActivity.setActivePowerChannelForTest(null)
        TermuxBridge.clearPendingForTest()
    }

    @After
    fun tearDown() {
        BistreAgentService.walFlushHook = origWalFlush
        BistreAgentService.cancelRunsHook = origCancelRuns
        BistreAgentService.recoverySchedulerHook = origRecoveryScheduler
        TermuxBridge.syncBackFromTermuxHook = origTermuxSyncBack
        MainActivity.setActivePowerChannelForTest(null)
        TermuxBridge.clearPendingForTest()
    }

    @Test
    fun termuxResultReceiverIsDeclaredNonExportedAndExplicitWithFlagMutable() {
        val component = ComponentName(app, TermuxResultReceiver::class.java)
        val info = app.packageManager.getReceiverInfo(component, 0)
        assertFalse("TermuxResultReceiver must be exported=false", info.exported)

        val resultIntent = TermuxBridge.buildResultIntent(app, 42, "abc123")
        assertEquals(TermuxResultReceiver::class.java.name, resultIntent.component?.className)
        assertEquals(42, resultIntent.getIntExtra(TermuxBridge.EXTRA_REQUEST_ID, -1))
        assertEquals("abc123", resultIntent.getStringExtra(TermuxBridge.EXTRA_NONCE))

        val flags = TermuxBridge.resultPendingIntentFlags()
        assertTrue((flags and PendingIntent.FLAG_ONE_SHOT) != 0)
        assertTrue((flags and PendingIntent.FLAG_MUTABLE) != 0)

        val pending = TermuxBridge.buildResultPendingIntent(app, 42, "abc123")
        assertNotNull(pending)

        val delivered = AtomicReference<Map<String, Any?>>()
        TermuxBridge.registerPendingForTest(42, "abc123") { delivered.set(it) }

        val receiver = TermuxResultReceiver()
        // Wrong nonce must be ignored.
        val wrongNonceIntent = Intent(app, TermuxResultReceiver::class.java).apply {
            putExtra(TermuxBridge.EXTRA_REQUEST_ID, 42)
            putExtra(TermuxBridge.EXTRA_NONCE, "wrong")
            putExtra("result", Bundle().apply { putInt("exitCode", 0); putString("stdout", "bad") })
        }
        receiver.onReceive(app, wrongNonceIntent)
        assertEquals(null, delivered.get())

        // Exact nonce delivers bounded stdout/exitCode.
        val okIntent = Intent(app, TermuxResultReceiver::class.java).apply {
            putExtra(TermuxBridge.EXTRA_REQUEST_ID, 42)
            putExtra(TermuxBridge.EXTRA_NONCE, "abc123")
            putExtra(
                "result",
                Bundle().apply {
                    putInt("err", Activity.RESULT_OK)
                    putInt("exitCode", 0)
                    putString("stdout", "hello from termux")
                },
            )
        }
        receiver.onReceive(app, okIntent)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(true, delivered.get()?.get("ok"))
        assertEquals("hello from termux", delivered.get()?.get("outputText"))
    }

    @Test
    fun termuxFinishWithStageSyncMarshalsNullStageCallbackToMainHandler() {
        val callbackRanOnMain = AtomicBoolean(false)
        val delivered = AtomicReference<Map<String, Any?>>()
        val worker = Thread {
            TermuxBridge.finishWithStageSync(
                appCtx = app,
                stageSession = null,
                ok = true,
                outputText = "unstaged output",
            ) { payload ->
                callbackRanOnMain.set(Looper.myLooper() == Looper.getMainLooper())
                delivered.set(payload)
            }
        }
        worker.start()
        worker.join(3_000L)

        // Not delivered synchronously on the worker thread; queued on mainHandler.
        assertEquals(null, delivered.get())
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertTrue("Null-stage callback must execute on main looper", callbackRanOnMain.get())
        assertEquals(true, delivered.get()?.get("ok"))
        assertEquals("unstaged output", delivered.get()?.get("outputText"))
    }

    @Test
    fun termuxFinishWithStageSyncCatchesSyncBackExceptionAndDeliversErrorOnMainHandler() {
        val syncAttempted = CountDownLatch(1)
        val callbackRanOnMain = AtomicBoolean(false)
        val delivered = AtomicReference<Map<String, Any?>>()
        TermuxBridge.syncBackFromTermuxHook = { _, _ ->
            syncAttempted.countDown()
            throw IllegalStateException("disk full during sync")
        }
        val fakeSession = SafWorkspaceMirror.TermuxStageSession(
            sourceDir = app.cacheDir,
            stagedDir = app.cacheDir,
            baselineHashes = emptyMap(),
        )

        TermuxBridge.finishWithStageSync(
            appCtx = app,
            stageSession = fakeSession,
            ok = true,
            outputText = "cmd ok",
        ) { payload ->
            callbackRanOnMain.set(Looper.myLooper() == Looper.getMainLooper())
            delivered.set(payload)
        }

        assertTrue(syncAttempted.await(3, TimeUnit.SECONDS))
        val deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(3)
        while (delivered.get() == null && System.nanoTime() < deadline) {
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            Thread.sleep(10)
        }
        assertTrue("Error payload must be delivered on mainHandler", callbackRanOnMain.get())
        assertEquals(false, delivered.get()?.get("ok"))
        val output = delivered.get()?.get("outputText") as? String
        assertNotNull(output)
        assertTrue(output!!.contains("cmd ok"))
        assertTrue(output.contains("disk full during sync"))
    }

    @Test
    fun fgsTypeBitmaskGatesMicrophoneByActiveFlagAndRecordAudioPermission() {
        val svcInfo = app.packageManager.getServiceInfo(
            ComponentName(app, BistreAgentService::class.java),
            0,
        )
        val declared = svcInfo.foregroundServiceType
        assertTrue((declared and ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC) != 0)
        assertTrue((declared and ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE) != 0)
        assertTrue((declared and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK) != 0)
        assertTrue((declared and ServiceInfo.FOREGROUND_SERVICE_TYPE_SHORT_SERVICE) != 0)
        assertEquals(0, declared and ServiceInfo.FOREGROUND_SERVICE_TYPE_SPECIAL_USE)

        val textOnly = BistreAgentService.computeForegroundServiceType(
            context = app,
            needsMic = false,
            needsMediaPlayback = false,
        )
        assertEquals(ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC, textOnly)
        assertEquals(0, textOnly and ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)

        // Mic requested without RECORD_AUDIO must NOT include MICROPHONE bit.
        val micWithoutPerm = BistreAgentService.computeForegroundServiceType(
            context = app,
            needsMic = true,
            needsMediaPlayback = false,
        )
        assertEquals(0, micWithoutPerm and ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)

        // Grant RECORD_AUDIO -> MICROPHONE bit is enabled when needsMic = true.
        Shadows.shadowOf(app).grantPermissions(Manifest.permission.RECORD_AUDIO)
        val micWithPerm = BistreAgentService.computeForegroundServiceType(
            context = app,
            needsMic = true,
            needsMediaPlayback = true,
        )
        assertTrue((micWithPerm and ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC) != 0)
        assertTrue((micWithPerm and ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE) != 0)
        assertTrue((micWithPerm and ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK) != 0)

        // Text-only run with RECORD_AUDIO granted STILL must not pass MICROPHONE bit.
        val textOnlyWithPerm = BistreAgentService.computeForegroundServiceType(
            context = app,
            needsMic = false,
            needsMediaPlayback = false,
        )
        assertEquals(0, textOnlyWithPerm and ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE)
    }

    @Test
    fun onTimeoutOneArgAndTwoArgFlushWalOffMainThreadAndStopSelfWithoutPowerChannel() {
        for (useTwoArg in listOf(false, true)) {
            val flushCalled = CountDownLatch(1)
            val recoveryCalled = CountDownLatch(1)
            val ranOffMainThread = AtomicBoolean(false)
            val observedTimeoutMs = AtomicLong(0L)

            BistreAgentService.walFlushHook = { timeoutMs ->
                observedTimeoutMs.set(timeoutMs)
                ranOffMainThread.set(Looper.myLooper() != Looper.getMainLooper())
                flushCalled.countDown()
                true
            }
            BistreAgentService.recoverySchedulerHook = { _ ->
                recoveryCalled.countDown()
            }

            val controller = Robolectric.buildService(BistreAgentService::class.java).create()
            val service = controller.get()
            if (useTwoArg) {
                service.onTimeout(202, ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC)
            } else {
                service.onTimeout(101)
            }

            assertTrue("WAL flush hook must execute", flushCalled.await(3, TimeUnit.SECONDS))
            assertTrue("Recovery scheduler must execute", recoveryCalled.await(3, TimeUnit.SECONDS))
            service.lastTimeoutFinishThread?.join(3_000L)
            assertTrue("WAL flush must run off the main thread", ranOffMainThread.get())
            assertTrue(
                "WAL flush timeout must be bounded <= 1500 ms",
                observedTimeoutMs.get() in 1L..BistreAgentService.WAL_FLUSH_TIMEOUT_MS,
            )

            Shadows.shadowOf(Looper.getMainLooper()).idle()
            assertTrue("Service must stopSelf after timeout flush", Shadows.shadowOf(service).isStoppedBySelf)
        }
    }

    @Test
    fun actionStopAwaitsBoundedRunCancelHookOffMainThreadBeforeStoppingService() {
        val cancelStarted = CountDownLatch(1)
        val allowCancelFinish = CountDownLatch(1)
        val ranOffMainThread = AtomicBoolean(false)
        val observedTimeoutMs = AtomicLong(0L)
        BistreAgentService.cancelRunsHook = { timeoutMs ->
            observedTimeoutMs.set(timeoutMs)
            ranOffMainThread.set(Looper.myLooper() != Looper.getMainLooper())
            cancelStarted.countDown()
            allowCancelFinish.await(3, TimeUnit.SECONDS)
            1
        }
        val stopIntent = Intent(app, BistreAgentService::class.java).apply {
            action = BistreAgentService.ACTION_STOP
        }
        val controller = Robolectric.buildService(BistreAgentService::class.java, stopIntent)
            .create()
            .startCommand(0, 7)
        val service = controller.get()

        assertTrue("Cancel hook must start", cancelStarted.await(3, TimeUnit.SECONDS))
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertFalse(
            "Service must NOT stopSelf while bounded run cancellation is still in progress",
            Shadows.shadowOf(service).isStoppedBySelf,
        )

        allowCancelFinish.countDown()
        service.lastStopFinishThread?.join(3_000L)
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertTrue("Cancel hook must run off the main thread", ranOffMainThread.get())
        assertTrue(
            "Cancel timeout must be bounded <= 1500 ms",
            observedTimeoutMs.get() in 1L..BistreAgentService.RUN_CANCEL_TIMEOUT_MS,
        )
        assertTrue("Service must stopSelf after cancel hook completes", Shadows.shadowOf(service).isStoppedBySelf)
    }

    @Test
    fun agentRecoveryWorkerRetriesBeforeCapAndSucceedsWhenAttached() {
        val nm = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val shadowNm = Shadows.shadowOf(nm)
        Shadows.shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        MainActivity.setActivePowerChannelForTest(null)

        val initialWorker = TestListenableWorkerBuilder<AgentRecoveryWorker>(app)
            .setRunAttemptCount(0)
            .build()
        assertEquals(ListenableWorker.Result.retry(), runBlocking { initialWorker.doWork() })

        val lastRetryWorker = TestListenableWorkerBuilder<AgentRecoveryWorker>(app)
            .setRunAttemptCount(AgentRecoveryWorker.MAX_RETRY_ATTEMPTS - 1)
            .build()
        assertEquals(ListenableWorker.Result.retry(), runBlocking { lastRetryWorker.doWork() })
        assertEquals(null, shadowNm.getNotification(AgentRecoveryWorker.PAUSED_NOTIFICATION_ID))

        val dummyMessenger = Proxy.newProxyInstance(
            BinaryMessenger::class.java.classLoader,
            arrayOf(BinaryMessenger::class.java),
        ) { _, _, _ -> null } as BinaryMessenger
        MainActivity.setActivePowerChannelForTest(MethodChannel(dummyMessenger, "dev.bistre.app/power_guard"))

        val workerWhenAttached = TestListenableWorkerBuilder<AgentRecoveryWorker>(app)
            .setRunAttemptCount(AgentRecoveryWorker.MAX_RETRY_ATTEMPTS)
            .build()
        assertEquals(ListenableWorker.Result.success(), runBlocking { workerWhenAttached.doWork() })
        assertEquals(null, shadowNm.getNotification(AgentRecoveryWorker.PAUSED_NOTIFICATION_ID))
    }

    @Test
    fun agentRecoveryWorkerPostsResumeNotificationAtRetryCapWhenDetached() {
        val nm = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val shadowNm = Shadows.shadowOf(nm)
        Shadows.shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        MainActivity.setActivePowerChannelForTest(null)

        val cappedWorker = TestListenableWorkerBuilder<AgentRecoveryWorker>(app)
            .setRunAttemptCount(AgentRecoveryWorker.MAX_RETRY_ATTEMPTS)
            .build()
        assertEquals(ListenableWorker.Result.success(), runBlocking { cappedWorker.doWork() })

        val notif = shadowNm.getNotification(AgentRecoveryWorker.PAUSED_NOTIFICATION_ID)
        assertNotNull("Expected paused-run notification at retry cap", notif)
        assertEquals(BistreAgentService.COMPLETION_CHANNEL_ID, notif.channelId)
        assertEquals(
            app.getString(R.string.agent_notif_paused_resume),
            notif.extras.getCharSequence(android.app.Notification.EXTRA_TEXT)?.toString(),
        )
        assertNotNull("Paused notification must launch MainActivity", notif.contentIntent)
        val launchIntent = Shadows.shadowOf(notif.contentIntent).savedIntent
        assertEquals(MainActivity::class.java.name, launchIntent.component?.className)
    }

    @Test
    fun agentRecoveryWorkerCompletesCleanlyAtRetryCapWithoutNotificationPermission() {
        val nm = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val shadowNm = Shadows.shadowOf(nm)
        Shadows.shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        MainActivity.setActivePowerChannelForTest(null)

        val cappedWorker = TestListenableWorkerBuilder<AgentRecoveryWorker>(app)
            .setRunAttemptCount(AgentRecoveryWorker.MAX_RETRY_ATTEMPTS)
            .build()
        assertEquals(ListenableWorker.Result.success(), runBlocking { cappedWorker.doWork() })
        assertEquals(null, shadowNm.getNotification(AgentRecoveryWorker.PAUSED_NOTIFICATION_ID))
    }

    @Test
    fun agentRecoveryWorkerProvidesForegroundInfoForExpeditedWork() {
        val worker = TestListenableWorkerBuilder<AgentRecoveryWorker>(app).build()
        val fgInfo = runBlocking { worker.getForegroundInfo() }
        assertEquals(BistreAgentService.RECOVERY_NOTIFICATION_ID, fgInfo.notificationId)
        assertEquals(BistreAgentService.CHANNEL_ID, fgInfo.notification.channelId)
        assertEquals(ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC, fgInfo.foregroundServiceType)

        val sysFgService = app.packageManager.getServiceInfo(
            ComponentName(app, "androidx.work.impl.foreground.SystemForegroundService"),
            0,
        )
        assertTrue(
            "SystemForegroundService must declare FOREGROUND_SERVICE_TYPE_DATA_SYNC",
            (sysFgService.foregroundServiceType and ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC) != 0,
        )
    }

    @Test
    fun completionNotificationChannelIsAudibleAndSeparateFromSilentAgentChannel() {
        BistreAgentService.ensureAgentChannel(app)
        BistreAgentService.ensureCompletionChannel(app)
        val nm = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val agentChannel = nm.getNotificationChannel(BistreAgentService.CHANNEL_ID)
        val completionChannel = nm.getNotificationChannel(BistreAgentService.COMPLETION_CHANNEL_ID)
        assertNotNull(agentChannel)
        assertNotNull(completionChannel)
        assertEquals(NotificationManager.IMPORTANCE_LOW, agentChannel.importance)
        assertEquals(NotificationManager.IMPORTANCE_DEFAULT, completionChannel.importance)
    }

    @Test
    fun workManagerAutoInitIsDisabledAndScheduleRecoveryWorkerInitializesLazily() {
        val providerInfo = app.packageManager.getProviderInfo(
            ComponentName(app, "androidx.startup.InitializationProvider"),
            PackageManager.GET_META_DATA,
        )
        val hasWorkManagerInit = providerInfo.metaData
            ?.containsKey("androidx.work.WorkManagerInitializer") == true
        assertFalse(
            "WorkManagerInitializer must be removed from androidx.startup.InitializationProvider",
            hasWorkManagerInit,
        )
        assertFalse(
            "WorkManager must not auto-initialize before scheduleRecoveryWorker",
            WorkManager.isInitialized(),
        )

        BistreAgentService.scheduleRecoveryWorker(app)
        assertTrue(
            "scheduleRecoveryWorker must lazily initialize WorkManager",
            WorkManager.isInitialized(),
        )
        val workInfos = WorkManager.getInstance(app)
            .getWorkInfosForUniqueWork("bistre_agent_recovery")
            .get(5, TimeUnit.SECONDS)
        assertTrue("Expected bistre_agent_recovery work to be enqueued", workInfos.isNotEmpty())
    }
}
