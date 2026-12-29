package dev.bistre.bistre_app

import android.app.Notification
import android.app.NotificationChannel
import android.app.NotificationManager
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.net.ConnectivityManager
import android.net.Network
import android.net.wifi.WifiManager
import android.os.Handler
import android.os.PowerManager
import android.util.Log
import androidx.core.app.NotificationCompat

/**
 * Owns foreground-service wake/Wi-Fi locks, network watcher callbacks, and notification
 * channels/builders for [BistreAgentService] with deterministic, leak-free teardown.
 */
internal class AgentServiceResources(
    private val context: Context,
    private val mainHandler: Handler,
    private val isServiceRunning: () -> Boolean,
    private val onPowerEvent: (String) -> Boolean = { MainActivity.emitPowerEvent(it) },
) {
    private var wakeLock: PowerManager.WakeLock? = null
    private var wifiLock: WifiManager.WifiLock? = null
    private var networkCallback: ConnectivityManager.NetworkCallback? = null

    private val wakeLockRenewal = object : Runnable {
        override fun run() {
            val wl = wakeLock
            if (!isServiceRunning() || wl == null) return
            try {
                wl.acquire(WAKE_LOCK_LEASE_MS)
                mainHandler.postDelayed(this, WAKE_LOCK_RENEW_MS)
            } catch (err: Throwable) {
                Log.w(
                    "Bistre",
                    "WakeLock renewal failed: ${err.javaClass.simpleName}: ${err.message}. " +
                        "Restart the agent run if background execution stalls.",
                )
            }
        }
    }

    internal val hasWakeLockForTest: Boolean
        get() = wakeLock?.isHeld == true

    internal val hasWifiLockForTest: Boolean
        get() = wifiLock?.isHeld == true

    internal val hasNetworkCallbackForTest: Boolean
        get() = networkCallback != null

    fun acquireLocks() {
        if (wakeLock?.isHeld != true) {
            val pm = context.getSystemService(Context.POWER_SERVICE) as? PowerManager
            wakeLock = try {
                pm?.newWakeLock(
                    PowerManager.PARTIAL_WAKE_LOCK,
                    "Bistre::ActiveAgentRunWakeLock",
                )?.apply {
                    setReferenceCounted(false)
                    // Bounded 30-minute lease renewed every 25 minutes so crashes never leak wake locks.
                    acquire(WAKE_LOCK_LEASE_MS)
                }
            } catch (err: Throwable) {
                Log.w(
                    "Bistre",
                    "WakeLock acquire failed: ${err.javaClass.simpleName}: ${err.message}. " +
                        "Check WAKE_LOCK permission and battery restrictions.",
                )
                null
            }
        }
        mainHandler.removeCallbacks(wakeLockRenewal)
        if (wakeLock != null) {
            mainHandler.postDelayed(wakeLockRenewal, WAKE_LOCK_RENEW_MS)
        }
        if (wifiLock?.isHeld != true) {
            val wm = context.applicationContext.getSystemService(Context.WIFI_SERVICE) as? WifiManager
            wifiLock = try {
                wm?.createWifiLock(
                    WifiManager.WIFI_MODE_FULL_LOW_LATENCY,
                    "Bistre::ActiveAgentWifiLock",
                )?.apply {
                    setReferenceCounted(false)
                    acquire()
                }
            } catch (err: Throwable) {
                Log.w(
                    "Bistre",
                    "WifiLock acquire failed: ${err.javaClass.simpleName}: ${err.message}. " +
                        "Background Wi-Fi latency may increase while the screen is off.",
                )
                null
            }
        }
    }

    fun releaseLocks() {
        mainHandler.removeCallbacks(wakeLockRenewal)
        val wl = wakeLock
        wakeLock = null
        if (wl != null) {
            try {
                if (wl.isHeld) wl.release()
            } catch (err: Throwable) {
                Log.w("Bistre", "WakeLock release failed: ${err.javaClass.simpleName}: ${err.message}.")
            }
        }
        val wifi = wifiLock
        wifiLock = null
        if (wifi != null) {
            try {
                if (wifi.isHeld) wifi.release()
            } catch (err: Throwable) {
                Log.w("Bistre", "WifiLock release failed: ${err.javaClass.simpleName}: ${err.message}.")
            }
        }
    }

    fun registerNetworkWatcher() {
        if (networkCallback != null) return
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return
        val cb = object : ConnectivityManager.NetworkCallback() {
            override fun onAvailable(network: Network) {
                onPowerEvent("network_restored")
            }

            override fun onLost(network: Network) {
                onPowerEvent("network_lost")
            }
        }
        try {
            cm.registerDefaultNetworkCallback(cb)
            networkCallback = cb
        } catch (err: Throwable) {
            Log.w(
                "Bistre",
                "Network watcher registration failed: ${err.javaClass.simpleName}: ${err.message}. " +
                    "Verify ACCESS_NETWORK_STATE permission.",
            )
        }
    }

    fun unregisterNetworkWatcher() {
        val cb = networkCallback ?: return
        networkCallback = null
        val cm = context.getSystemService(Context.CONNECTIVITY_SERVICE) as? ConnectivityManager
            ?: return
        try {
            cm.unregisterNetworkCallback(cb)
        } catch (err: Throwable) {
            Log.w(
                "Bistre",
                "Network watcher unregister failed: ${err.javaClass.simpleName}: ${err.message}.",
            )
        }
    }

    fun cancelForegroundNotification() {
        val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
            ?: return
        try {
            nm.cancel(BistreAgentService.NOTIFICATION_ID)
        } catch (err: Throwable) {
            Log.w(
                "Bistre",
                "Foreground notification cancel failed: ${err.javaClass.simpleName}: ${err.message}.",
            )
        }
    }

    fun resolveNotificationSummary(
        rawSummary: String?,
        activeCount: Int,
        keepReady: Boolean,
    ): String {
        val clean = rawSummary?.trim().orEmpty()
        if (activeCount <= 0 && keepReady) {
            return context.getString(R.string.agent_notif_ready_background)
        }
        if (clean.isEmpty() ||
            clean.equals("Ready in background", ignoreCase = true) ||
            clean.equals("AI agent active", ignoreCase = true)
        ) {
            return if (keepReady && activeCount <= 0) {
                context.getString(R.string.agent_notif_ready_background)
            } else {
                context.getString(R.string.agent_notif_running_single)
            }
        }
        return clean
    }

    fun buildForegroundNotification(
        activeCount: Int,
        summary: String,
        keepReady: Boolean,
    ): Notification {
        val openIntent = Intent(context, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPending = PendingIntent.getActivity(
            context,
            0,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val stopIntent = Intent(context, BistreAgentService::class.java).apply {
            action = BistreAgentService.ACTION_STOP
        }
        val stopPending = PendingIntent.getService(
            context,
            1,
            stopIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val title = when {
            activeCount <= 0 && keepReady -> context.getString(R.string.agent_notif_title)
            activeCount <= 1 -> context.getString(R.string.agent_notif_title)
            else -> context.resources.getQuantityString(
                R.plurals.agent_notif_running_multi,
                activeCount,
                activeCount,
            )
        }
        return NotificationCompat.Builder(context, BistreAgentService.CHANNEL_ID)
            .setContentTitle(title)
            .setContentText(summary)
            .setSmallIcon(R.drawable.ic_stat_bistre)
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .setContentIntent(contentPending)
            .addAction(0, context.getString(R.string.agent_notif_stop), stopPending)
            .build()
    }

    companion object {
        private const val WAKE_LOCK_LEASE_MS = 30L * 60L * 1000L
        private const val WAKE_LOCK_RENEW_MS = 25L * 60L * 1000L

        fun ensureAgentChannel(context: Context) {
            val nm = context.getSystemService(Context.NOTIFICATION_SERVICE) as? NotificationManager
                ?: return
            val channel = NotificationChannel(
                BistreAgentService.CHANNEL_ID,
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
                BistreAgentService.COMPLETION_CHANNEL_ID,
                context.getString(R.string.agent_completion_channel_name),
                NotificationManager.IMPORTANCE_DEFAULT,
            ).apply {
                description = context.getString(R.string.agent_completion_channel_desc)
                setShowBadge(true)
            }
            nm.createNotificationChannel(channel)
        }
    }
}
