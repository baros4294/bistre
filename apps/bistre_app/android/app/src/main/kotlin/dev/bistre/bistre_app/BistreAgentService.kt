package dev.bistre.bistre_app

import android.Manifest
import android.app.ForegroundServiceStartNotAllowedException
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.util.Log
import androidx.core.content.ContextCompat
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Run-scoped Android foreground service for active Bistre agent runs and voice/media sessions
 * (`3C P1-2`, `3B D3-4`, ADR-0012, ADR-0013).
 *
 * Lifecycle invariants:
 * - Declares `dataSync|microphone|mediaPlayback|shortService` in the manifest, but passes ONLY the
 *   dynamically active, permission-satisfied FGS type bitmask to `startForeground()`.
 * - Implements both 1-arg `onTimeout(startId)` (API 34) and 2-arg `onTimeout(startId, fgsType)`
 *   (API 35+), flushing the Rust SQLite WAL over JNI on a worker thread with a bounded latch.
 * - Wires the notification Stop button (`ACTION_STOP`) directly to bounded Rust run cancellation
 *   and tears down locks, network callbacks, and notifications on every exit path.
 */
class BistreAgentService : Service() {

    private var lastActiveCount = 0
    private val mainHandler = Handler(Looper.getMainLooper())
    private val timeoutHandled = AtomicBoolean(false)
    private val stopHandled = AtomicBoolean(false)
    private val destroyed = AtomicBoolean(false)
    internal val resourcesHolder: AgentServiceResources by lazy {
        AgentServiceResources(
            context = this,
            mainHandler = mainHandler,
            isServiceRunning = { isRunning && !destroyed.get() },
        )
    }

    @Volatile
    internal var lastTimeoutFinishThread: Thread? = null

    @Volatile
    internal var lastStopFinishThread: Thread? = null

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        if (intent == null) {
            Log.w(
                "Bistre",
                "Foreground service restart aborted: Android delivered a null intent. " +
                    "Re-open Bistre if an agent run needs to resume.",
            )
            stopAgentService(startId)
            return START_NOT_STICKY
        }
        val action = intent.action ?: ACTION_START
        if (action == ACTION_STOP) {
            handleActionStop(startId)
            return START_NOT_STICKY
        }

        timeoutHandled.set(false)
        stopHandled.set(false)
        val activeCount = intent.getIntExtra(EXTRA_ACTIVE_COUNT, 1)
        val holdLocks = intent.getBooleanExtra(EXTRA_HOLD_LOCKS, true)
        val keepReady = intent.getBooleanExtra(EXTRA_KEEP_READY, false)
        val needsMic = intent.getBooleanExtra(EXTRA_NEEDS_MIC, false)
        val needsMediaPlayback = intent.getBooleanExtra(EXTRA_NEEDS_MEDIA_PLAYBACK, false)
        lastActiveCount = activeCount

        val summary = resourcesHolder.resolveNotificationSummary(
            rawSummary = intent.getStringExtra(EXTRA_SUMMARY),
            activeCount = activeCount,
            keepReady = keepReady,
        )
        ensureAgentChannel(this)
        ensureCompletionChannel(this)
        val notification = resourcesHolder.buildForegroundNotification(activeCount, summary, keepReady)

        val fgsType = computeForegroundServiceType(
            context = this,
            needsMic = needsMic,
            needsMediaPlayback = needsMediaPlayback,
        )
        try {
            startForeground(NOTIFICATION_ID, notification, fgsType)
        } catch (err: Throwable) {
            Log.w(
                "Bistre",
                "Foreground service start failed: ${err.javaClass.simpleName}: ${err.message}. " +
                    "Bring Bistre to the foreground and retry.",
            )
            stopAgentService(startId)
            return START_NOT_STICKY
        }

        isRunning = true
        // Never hold wake/Wi-Fi locks when idle keep-ready or waiting for user approval.
        if (holdLocks && activeCount > 0) {
            resourcesHolder.acquireLocks()
        } else {
            resourcesHolder.releaseLocks()
        }
        resourcesHolder.registerNetworkWatcher()
        // Never restarted by the system after the process is killed; the app restarts it per run.
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        if (lastActiveCount <= 0) {
            stopAgentService(startId = null)
        }
        super.onTaskRemoved(rootIntent)
    }

    override fun onTimeout(startId: Int) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            super.onTimeout(startId)
        }
        handleOsTimeout(startId)
    }

    override fun onTimeout(startId: Int, fgsType: Int) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.VANILLA_ICE_CREAM) {
            super.onTimeout(startId, fgsType)
        }
        handleOsTimeout(startId)
    }

    internal fun handleOsTimeout(startId: Int) {
        if (!timeoutHandled.compareAndSet(false, true)) return
        isRunning = false
        val appCtx = applicationContext
        // Best-effort UI notification if Flutter is attached; WAL durability never depends on it.
        MainActivity.emitPowerEvent("os_timeout_imminent")

        val flushDone = CountDownLatch(1)
        val flushThread = Thread({
            try {
                walFlushHook(WAL_FLUSH_TIMEOUT_MS)
            } catch (err: Throwable) {
                Log.w(
                    "Bistre",
                    "Foreground timeout WAL flush failed: ${err.javaClass.simpleName}: ${err.message}. " +
                        "Restart Bistre to verify local journal recovery.",
                )
            } finally {
                flushDone.countDown()
            }
        }, "bistre-fgs-wal-flush").apply { isDaemon = true }
        flushThread.start()

        val finishThread = Thread({
            runCatching { flushDone.await(WAL_FLUSH_TIMEOUT_MS, TimeUnit.MILLISECONDS) }
            runCatching { recoverySchedulerHook(appCtx) }
            mainHandler.post {
                if (!destroyed.get()) {
                    stopAgentService(startId)
                }
            }
        }, "bistre-fgs-timeout-finish").apply { isDaemon = true }
        lastTimeoutFinishThread = finishThread
        finishThread.start()
    }

    internal fun handleActionStop(startId: Int) {
        if (!stopHandled.compareAndSet(false, true)) return
        isRunning = false
        lastActiveCount = 0
        MainActivity.emitPowerEvent("stop_requested")

        val cancelDone = CountDownLatch(1)
        val cancelThread = Thread({
            try {
                cancelRunsHook(RUN_CANCEL_TIMEOUT_MS)
            } catch (err: Throwable) {
                Log.w(
                    "Bistre",
                    "Foreground stop cancellation failed: ${err.javaClass.simpleName}: ${err.message}. " +
                        "Open Bistre to verify active runs stopped.",
                )
            } finally {
                cancelDone.countDown()
            }
        }, "bistre-fgs-stop-cancel").apply { isDaemon = true }
        cancelThread.start()

        val finishThread = Thread({
            runCatching { cancelDone.await(RUN_CANCEL_TIMEOUT_MS, TimeUnit.MILLISECONDS) }
            mainHandler.post {
                if (!destroyed.get()) {
                    stopAgentService(startId)
                }
            }
        }, "bistre-fgs-stop-finish").apply { isDaemon = true }
        lastStopFinishThread = finishThread
        finishThread.start()
    }

    override fun onDestroy() {
        destroyed.set(true)
        isRunning = false
        mainHandler.removeCallbacksAndMessages(null)
        resourcesHolder.unregisterNetworkWatcher()
        resourcesHolder.releaseLocks()
        resourcesHolder.cancelForegroundNotification()
        super.onDestroy()
    }

    private fun stopAgentService(startId: Int?) {
        isRunning = false
        resourcesHolder.unregisterNetworkWatcher()
        resourcesHolder.releaseLocks()
        runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
        resourcesHolder.cancelForegroundNotification()
        if (startId != null) {
            stopSelf(startId)
        } else {
            stopSelf()
        }
    }

    companion object {
        const val CHANNEL_ID = "bistre_agent_runs"
        const val NOTIFICATION_ID = 4201
        const val ACTION_START = "dev.bistre.action.START_AGENT_FGS"
        const val ACTION_STOP = "dev.bistre.action.STOP_AGENT_FGS"
        const val EXTRA_ACTIVE_COUNT = "active_count"
        const val EXTRA_SUMMARY = "summary"
        const val EXTRA_HOLD_LOCKS = "hold_locks"
        const val EXTRA_KEEP_READY = "keep_ready"
        const val EXTRA_NEEDS_MIC = "needs_mic"
        const val EXTRA_NEEDS_MEDIA_PLAYBACK = "needs_media_playback"

        /** Hard latch bound (`<= 1500 ms`) for JNI WAL flush during `onTimeout`. */
        const val WAL_FLUSH_TIMEOUT_MS = 1_500L
        const val RUN_CANCEL_TIMEOUT_MS = 1_500L

        const val COMPLETION_CHANNEL_ID = "bistre_completion_alerts"
        const val COMPLETION_NOTIFICATION_ID = 4202
        const val RECOVERY_NOTIFICATION_ID = 4203

        @Volatile
        var isRunning: Boolean = false
            private set

        @JvmStatic
        private external fun nativeFlushWalCheckpoint(timeoutMs: Long): Boolean

        @JvmStatic
        private external fun nativeCancelActiveRuns(timeoutMs: Long): Int

        @Volatile
        internal var walFlushHook: (Long) -> Boolean = { timeoutMs ->
            try {
                nativeFlushWalCheckpoint(timeoutMs)
            } catch (_: UnsatisfiedLinkError) {
                false
            }
        }

        @Volatile
        internal var cancelRunsHook: (Long) -> Int = { timeoutMs ->
            try {
                nativeCancelActiveRuns(timeoutMs)
            } catch (_: UnsatisfiedLinkError) {
                0
            }
        }

        @Volatile
        internal var recoverySchedulerHook: (Context) -> Unit = { ctx ->
            scheduleRecoveryWorker(ctx)
        }

        /**
         * Computes the dynamically active, permission-satisfied FGS type bitmask.
         * Never includes `FOREGROUND_SERVICE_TYPE_MICROPHONE` on text-only runs or when
         * `RECORD_AUDIO` has not been granted.
         */
        internal fun computeForegroundServiceType(
            context: Context,
            needsMic: Boolean = false,
            needsMediaPlayback: Boolean = false,
        ): Int {
            var mask = ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
            if (needsMediaPlayback) {
                mask = mask or ServiceInfo.FOREGROUND_SERVICE_TYPE_MEDIA_PLAYBACK
            }
            if (needsMic && Build.VERSION.SDK_INT >= Build.VERSION_CODES.R) {
                val hasMic = ContextCompat.checkSelfPermission(
                    context,
                    Manifest.permission.RECORD_AUDIO,
                ) == PackageManager.PERMISSION_GRANTED
                if (hasMic) {
                    mask = mask or ServiceInfo.FOREGROUND_SERVICE_TYPE_MICROPHONE
                }
            }
            return mask
        }

        fun start(
            context: Context,
            activeCount: Int,
            summary: String,
            holdLocks: Boolean = true,
            keepReady: Boolean = false,
            needsMic: Boolean = false,
            needsMediaPlayback: Boolean = false,
        ): Boolean {
            val intent = Intent(context, BistreAgentService::class.java).apply {
                action = ACTION_START
                putExtra(EXTRA_ACTIVE_COUNT, activeCount)
                putExtra(EXTRA_SUMMARY, summary)
                putExtra(EXTRA_HOLD_LOCKS, holdLocks)
                putExtra(EXTRA_KEEP_READY, keepReady)
                putExtra(EXTRA_NEEDS_MIC, needsMic)
                putExtra(EXTRA_NEEDS_MEDIA_PLAYBACK, needsMediaPlayback)
            }
            return try {
                context.startForegroundService(intent)
                true
            } catch (err: Throwable) {
                if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S &&
                    err is ForegroundServiceStartNotAllowedException
                ) {
                    Log.w(
                        "Bistre",
                        "Foreground service start blocked: OS background restriction denied launch (${err.message}). " +
                            "Open Bistre in the foreground to start the run.",
                    )
                } else {
                    Log.w(
                        "Bistre",
                        "Foreground service start failed: ${err.javaClass.simpleName}: ${err.message}. " +
                            "Retry after checking notification and battery settings.",
                    )
                }
                isRunning = false
                false
            }
        }

        fun stop(context: Context) {
            isRunning = false
            context.stopService(Intent(context, BistreAgentService::class.java))
        }

        fun ensureAgentChannel(context: Context) = AgentServiceResources.ensureAgentChannel(context)

        fun ensureCompletionChannel(context: Context) = AgentServiceResources.ensureCompletionChannel(context)

        fun scheduleRecoveryWorker(context: Context) {
            AgentRecoveryJobService.schedule(context)
        }
    }
}
