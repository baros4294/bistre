package dev.bistre.bistre_app

import android.Manifest
import android.app.ForegroundServiceStartNotAllowedException
import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.app.Service
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.net.ConnectivityManager
import android.net.Network
import android.net.wifi.WifiManager
import android.os.Build
import android.os.Handler
import android.os.IBinder
import android.os.Looper
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.content.ContextCompat
import androidx.work.Configuration
import androidx.work.ExistingWorkPolicy
import androidx.work.OneTimeWorkRequestBuilder
import androidx.work.OutOfQuotaPolicy
import androidx.work.WorkManager
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean

/**
 * Run-scoped Android foreground service for active Bistre agent runs and voice/media sessions
 * (`3C P1-2`, `3B D3-4`, ADR-0012, ADR-0013).
 *
 * Lifecycle invariants:
 * - Declares `dataSync|microphone|mediaPlayback|shortService` in the manifest, but passes ONLY the
 *   dynamically active, permission-satisfied FGS type bitmask to `startForeground()` (never
 *   including `FOREGROUND_SERVICE_TYPE_MICROPHONE` on text-only runs or without `RECORD_AUDIO`).
 * - Implements BOTH 1-arg `onTimeout(startId)` (API 34) and 2-arg `onTimeout(startId, fgsType)`
 *   (API 35+), flushing the Rust SQLite WAL directly over JNI on a dedicated worker thread with a
 *   bounded `<= 1500 ms` latch before `stopSelf()`, never blocking the main thread or relying on
 *   async Flutter `MethodChannel` delivery.
 * - Wires the localized notification Stop button (`ACTION_STOP` / `agent_notif_stop`) directly to
 *   bounded Rust run cancellation over JNI in addition to notifying any attached Flutter channel.
 */
class BistreAgentService : Service() {

    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null
    private var lastActiveCount = 0
    private val mainHandler = Handler(Looper.getMainLooper())
    private val timeoutHandled = AtomicBoolean(false)
    private val stopHandled = AtomicBoolean(false)
    @Volatile
    internal var lastTimeoutFinishThread: Thread? = null
    @Volatile
    internal var lastStopFinishThread: Thread? = null
    private val wakeLockRenewal = object : Runnable {
        override fun run() {
            val wl = wakeLock
            if (!isRunning || wl == null) return
            runCatching { wl.acquire(WAKE_LOCK_LEASE_MS) }
            mainHandler.postDelayed(this, WAKE_LOCK_RENEW_MS)
        }
    }

    override fun onBind(intent: Intent?): IBinder? = null

    override fun onStartCommand(intent: Intent?, flags: Int, startId: Int): Int {
        val action = intent?.action ?: ACTION_START
        if (action == ACTION_STOP) {
            handleActionStop(startId)
            return START_NOT_STICKY
        }

        timeoutHandled.set(false)
        stopHandled.set(false)
        val activeCount = intent?.getIntExtra(EXTRA_ACTIVE_COUNT, 1) ?: 1
        val holdLocks = intent?.getBooleanExtra(EXTRA_HOLD_LOCKS, true) ?: true
        val keepReady = intent?.getBooleanExtra(EXTRA_KEEP_READY, false) ?: false
        val needsMic = intent?.getBooleanExtra(EXTRA_NEEDS_MIC, false) ?: false
        val needsMediaPlayback = intent?.getBooleanExtra(EXTRA_NEEDS_MEDIA_PLAYBACK, false) ?: false
        lastActiveCount = activeCount

        val summary = resolveNotificationSummary(
            rawSummary = intent?.getStringExtra(EXTRA_SUMMARY),
            activeCount = activeCount,
            keepReady = keepReady,
        )
        ensureNotificationChannel()
        val notification = buildNotification(activeCount, summary, keepReady)

        val fgsType = computeForegroundServiceType(
            context = this,
            needsMic = needsMic,
            needsMediaPlayback = needsMediaPlayback,
        )
        try {
            startForeground(NOTIFICATION_ID, notification, fgsType)
        } catch (err: Throwable) {
            Log.w("Bistre", "startForeground failed: ${err.javaClass.simpleName}: ${err.message}")
            isRunning = false
            releaseLocks()
            stopSelf(startId)
            return START_NOT_STICKY
        }

        isRunning = true
        // Never hold wake/Wi-Fi locks when idle keep-ready or waiting for user approval.
        if (holdLocks && activeCount > 0) acquireLocks() else releaseLocks()
        registerNetworkWatcher()
        // Never restarted by the system after the process is killed; the app restarts it per run.
        return START_NOT_STICKY
    }

    override fun onTaskRemoved(rootIntent: Intent?) {
        if (lastActiveCount <= 0) {
            isRunning = false
            releaseLocks()
            runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
            stopSelf()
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
                Log.w("Bistre", "FGS timeout WAL flush failed: ${err.javaClass.simpleName}")
            } finally {
                flushDone.countDown()
            }
        }, "bistre-fgs-wal-flush").apply { isDaemon = true }
        flushThread.start()

        val finishThread = Thread({
            runCatching { flushDone.await(WAL_FLUSH_TIMEOUT_MS, TimeUnit.MILLISECONDS) }
            runCatching { recoverySchedulerHook(appCtx) }
            mainHandler.post {
                releaseLocks()
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                stopSelf(startId)
            }
        }, "bistre-fgs-timeout-finish").apply { isDaemon = true }
        lastTimeoutFinishThread = finishThread
        finishThread.start()
    }

    override fun onDestroy() {
        isRunning = false
        unregisterNetworkWatcher()
        releaseLocks()
        super.onDestroy()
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
                Log.w("Bistre", "FGS stop run cancel failed: ${err.javaClass.simpleName}")
            } finally {
                cancelDone.countDown()
            }
        }, "bistre-fgs-stop-cancel").apply { isDaemon = true }
        cancelThread.start()

        val finishThread = Thread({
            runCatching { cancelDone.await(RUN_CANCEL_TIMEOUT_MS, TimeUnit.MILLISECONDS) }
            mainHandler.post {
                releaseLocks()
                runCatching { stopForeground(STOP_FOREGROUND_REMOVE) }
                stopSelf(startId)
            }
        }, "bistre-fgs-stop-finish").apply { isDaemon = true }
        lastStopFinishThread = finishThread
        finishThread.start()
    }

    private fun resolveNotificationSummary(
        rawSummary: String?,
        activeCount: Int,
        keepReady: Boolean,
    ): String {
        val clean = rawSummary?.trim().orEmpty()
        if (activeCount <= 0 && keepReady) {
            return getString(R.string.agent_notif_ready_background)
        }
        if (clean.isEmpty() ||
            clean.equals("Ready in background", ignoreCase = true) ||
            clean.equals("AI agent active", ignoreCase = true)
        ) {
            return if (keepReady && activeCount <= 0) {
                getString(R.string.agent_notif_ready_background)
            } else {
                getString(R.string.agent_notif_running_single)
            }
        }
        return clean
    }

    private fun acquireLocks() {
        if (wakeLock?.isHeld != true) {
            val pm = getSystemService(Context.POWER_SERVICE) as? PowerManager
            wakeLock = pm?.newWakeLock(
                PowerManager.PARTIAL_WAKE_LOCK,
                "Bistre::ActiveAgentRunWakeLock",
            )?.apply {
                setReferenceCounted(false)
                // Bounded 30-minute lease renewed every 25 minutes so crashes never leak wake locks.
                acquire(WAKE_LOCK_LEASE_MS)
            }
        }
        mainHandler.removeCallbacks(wakeLockRenewal)
        if (wakeLock != null) {
            mainHandler.postDelayed(wakeLockRenewal, WAKE_LOCK_RENEW_MS)
        }
        if (wifiLock?.isHeld != true) {
            val wm = applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            wifiLock = wm?.createWifiLock(
                WifiManager.WIFI_MODE_FULL_LOW_LATENCY,
                "Bistre::ActiveAgentWifiLock",
            )?.apply {
                setReferenceCounted(false)
                acquire()
            }
        }
    }

    private fun releaseLocks() {
        mainHandler.removeCallbacks(wakeLockRenewal)
        runCatching {
            if (wakeLock?.isHeld == true) wakeLock?.release()
        }
        wakeLock = null
        runCatching {
            if (wifiLock?.isHeld == true) wifiLock?.release()
        }
        wifiLock = null
    }

    private fun registerNetworkWatcher() {
        if (networkCallback != null) return
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                MainActivity.emitPowerEvent("network_restored")
            }

            override fun onLost(network: Network) {
                MainActivity.emitPowerEvent("network_lost")
            }
        }
        runCatching {
            cm.registerDefaultNetworkCallback(cb)
            networkCallback = cb
        }
    }

    private fun unregisterNetworkWatcher() {
        val cb = networkCallback ?: return
        val cm = getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
        runCatching { cm?.unregisterNetworkCallback(cb) }
        networkCallback = null
    }

    private fun ensureNotificationChannel() {
        ensureAgentChannel(this)
        ensureCompletionChannel(this)
    }

    private fun buildNotification(activeCount: Int, summary: String, keepReady: Boolean): Notification {
        val openIntent = Intent(this, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPending = PendingIntent.getActivity(
            this,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = Intent(this, BistreAgentService::class.java).apply {
            action = ACTION_STOP
        }
        val stopPending = PendingIntent.getService(
            this,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val title = when {
            activeCount <= 0 && keepReady -> getString(R.string.agent_notif_title)
            activeCount <= 1 -> getString(R.string.agent_notif_title)
            else -> resources.getQuantityString(
                R.plurals.agent_notif_running_multi,
                activeCount,
                activeCount,
            )
        }
        return NotificationCompat.Builder(this, CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(summary)
            .setSmallIcon(R.drawable.ic_stat_bistre)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(contentPending)
            .addAction(0, getString(R.string.agent_notif_stop), stopPending)
            .build()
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
        private const val WAKE_LOCK_LEASE_MS = 30L * 60L * 1000L
        private const val WAKE_LOCK_RENEW_MS = 25L * 60L * 1000L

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
                    Log.w("Bistre", "FGS start denied by OS background restriction: ${err.message}")
                } else {
                    Log.w("Bistre", "FGS start failed: ${err.javaClass.simpleName}: ${err.message}")
                }
                isRunning = false
                false
            }
        }

        fun stop(context: Context) {
            isRunning = false
            context.stopService(Intent(context, BistreAgentService::class.java))
        }

        const val COMPLETION_CHANNEL_ID = "bistre_completion_alerts"
        const val COMPLETION_NOTIFICATION_ID = 4202
        const val RECOVERY_NOTIFICATION_ID = 4203

        fun ensureAgentChannel(context: Context) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            val channel = NotificationChannel(
                CHANNEL_ID,
                context.getString(R.string.agent_channel_name),
                NotificationManager.IMPORTANCE_LOW,
            ).apply {
                description = context.getString(R.string.agent_notif_running_single)
                setShowBadge(false)
            }
            nm.createNotificationChannel(channel)
        }

        fun ensureCompletionChannel(context: Context) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            val channel = NotificationChannel(
                COMPLETION_CHANNEL_ID,
                context.getString(R.string.agent_completion_channel_name),
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = context.getString(R.string.agent_completion_channel_desc)
                setShowBadge(true)
            }
            nm.createNotificationChannel(channel)
        }

        fun scheduleRecoveryWorker(context: Context) {
            val appContext = context.applicationContext
            if (!WorkManager.isInitialized()) {
                synchronized(this) {
                    if (!WorkManager.isInitialized()) {
                        WorkManager.initialize(appContext, Configuration.Builder().build())
                    }
                }
            }
            val req = OneTimeWorkRequestBuilder<AgentRecoveryWorker>()
                .setExpedited(OutOfQuotaPolicy.RUN_AS_NON_EXPEDITED_WORK_REQUEST)
                .build()
            WorkManager.getInstance(appContext).enqueueUniqueWork(
                "bistre_agent_recovery",
                ExistingWorkPolicy.REPLACE,
                req,
            )
        }
    }
}
