package dev.bistre.bistre_app

import android.Manifest
import android.app.Activity
import android.app.ActivityManager
import android.app.PendingIntent
import android.app.usage.UsageStatsManager
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.os.PowerManager
import android.os.SystemClock
import android.provider.Settings
import android.util.Log
import androidx.core.app.ActivityCompat
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import io.flutter.plugin.common.MethodChannel

/**
 * Owns Android power/battery/notification state queries, completion notifications, settings
 * deep-links, and runtime permission flows for notifications and Termux.
 */
internal class AndroidPowerBridge(
    private val activity: Activity,
    private val lifecycleCoordinator: AndroidLifecycleCoordinator,
) {
    private var pendingTermuxPermResult: MethodChannel.Result? = null
    private var termuxPermRequestedAtMs: Long = 0L
    private var pendingNotifPermResult: MethodChannel.Result? = null
    private var notifPermRequestedAtMs: Long = 0L

    fun currentPowerState(): Map<String, Any> {
        val pm = activity.getSystemService(Context.POWER_SERVICE) as? PowerManager
        val ignoring = pm?.isIgnoringBatteryOptimizations(activity.packageName) == true
        val am = activity.getSystemService(Context.ACTIVITY_SERVICE) as? ActivityManager
        val backgroundRestricted = am?.isBackgroundRestricted == true
        val notificationsEnabled = NotificationManagerCompat.from(activity).areNotificationsEnabled()
        val usm = activity.getSystemService(Context.USAGE_STATS_SERVICE) as? UsageStatsManager
        val standbyBucket = runCatching { usm?.appStandbyBucket ?: 0 }.getOrDefault(0)
        return mapOf(
            "fgsActive" to BistreAgentService.isRunning,
            "batteryUnrestricted" to ignoring,
            "backgroundRestricted" to backgroundRestricted,
            "notificationsEnabled" to notificationsEnabled,
            "standbyBucket" to standbyBucket,
        )
    }

    fun memoryInfoMap(): Map<String, Any> {
        val am = activity.getSystemService(Context.ACTIVITY_SERVICE) as ActivityManager
        val info = ActivityManager.MemoryInfo()
        am.getMemoryInfo(info)
        return mapOf(
            "lowRamDevice" to am.isLowRamDevice,
            "totalBytes" to info.totalMem,
        )
    }

    fun requestNotificationPermission(result: MethodChannel.Result) {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                activity,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
            if (granted) {
                result.success(currentPowerState())
            } else {
                pendingNotifPermResult?.success(currentPowerState())
                pendingNotifPermResult = result
                notifPermRequestedAtMs = SystemClock.elapsedRealtime()
                activity.requestPermissions(
                    arrayOf(Manifest.permission.POST_NOTIFICATIONS),
                    MainActivity.REQ_PERM_NOTIFICATION,
                )
            }
        } else {
            if (!NotificationManagerCompat.from(activity).areNotificationsEnabled()) {
                openNotificationSettings()
            }
            result.success(currentPowerState())
        }
    }

    fun handleNotificationPermissionResult(granted: Boolean) {
        val cb = pendingNotifPermResult
        pendingNotifPermResult = null
        val elapsed = SystemClock.elapsedRealtime() - notifPermRequestedAtMs
        val rationale = Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU &&
            ActivityCompat.shouldShowRequestPermissionRationale(
                activity,
                Manifest.permission.POST_NOTIFICATIONS,
            )
        if (!granted && elapsed < 250L && !rationale) {
            openNotificationSettings()
        }
        lifecycleCoordinator.deliverSuccess(cb, currentPowerState())
    }

    fun requestTermuxPermission(result: MethodChannel.Result) {
        val status = TermuxBridge.statusMap(activity)
        if (status["permissionGranted"] == true) {
            val map = status.toMutableMap()
            map["granted"] = true
            map["status"] = "granted"
            result.success(map)
            return
        }
        if (status["installed"] != true || status["permissionDeclared"] != true) {
            val map = status.toMutableMap()
            map["granted"] = false
            map["status"] = if (status["installed"] != true) "not_installed" else "not_declared"
            result.success(map)
            return
        }
        pendingTermuxPermResult?.success(
            status.toMutableMap().apply {
                this["granted"] = false
                this["status"] = "cancelled"
            },
        )
        pendingTermuxPermResult = result
        termuxPermRequestedAtMs = SystemClock.elapsedRealtime()
        activity.requestPermissions(arrayOf(TermuxBridge.PERMISSION), MainActivity.REQ_PERM_TERMUX)
    }

    fun handleTermuxPermissionResult(granted: Boolean) {
        val cb = pendingTermuxPermResult
        pendingTermuxPermResult = null
        val elapsed = SystemClock.elapsedRealtime() - termuxPermRequestedAtMs
        val rationale = ActivityCompat.shouldShowRequestPermissionRationale(
            activity,
            TermuxBridge.PERMISSION,
        )
        val status = when {
            granted -> "granted"
            elapsed < 250L && !rationale -> "settings_or_reinstall"
            else -> "denied"
        }
        val map = TermuxBridge.statusMap(activity).toMutableMap()
        map["granted"] = granted
        map["status"] = status
        lifecycleCoordinator.deliverSuccess(cb, map)
    }

    fun requestIgnoreBatteryOptimizations(): Map<String, Any> {
        val intent = Intent(Settings.ACTION_REQUEST_IGNORE_BATTERY_OPTIMIZATIONS).apply {
            data = Uri.parse("package:${activity.packageName}")
        }
        runCatching { activity.startActivity(intent) }
        return currentPowerState()
    }

    fun openAppSettings(): Boolean {
        val intent = Intent(Settings.ACTION_APPLICATION_DETAILS_SETTINGS).apply {
            data = Uri.parse("package:${activity.packageName}")
        }
        runCatching { activity.startActivity(intent) }
        return true
    }

    fun openWebLink(url: String): Boolean {
        val uri = Uri.parse(url)
        if (uri.scheme !in setOf("http", "https") || uri.host.isNullOrEmpty() || uri.userInfo != null) {
            return false
        }
        val view = Intent(Intent.ACTION_VIEW, uri).addCategory(Intent.CATEGORY_BROWSABLE)
        return runCatching { activity.startActivity(view) }
            .onFailure { Log.w("Bistre", "Link open failed: ${it.message}. Check installed browser apps.") }
            .isSuccess
    }

    fun showCompletionNotification(
        title: String,
        body: String,
        playSound: Boolean,
        urgency: String = "normal",
        threadId: String? = null,
    ): Boolean {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                activity,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) return false
        }
        val nm = NotificationManagerCompat.from(activity)
        if (!nm.areNotificationsEnabled()) return false
        BistreAgentService.ensureCompletionChannel(activity)
        val cleanThreadId = threadId?.trim()?.ifEmpty { null }
        val requestCode = notificationRequestCode(cleanThreadId)
        val isCritical = urgency.equals("critical", ignoreCase = true)
        val openIntent = Intent(activity, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_SINGLE_TOP or Intent.FLAG_ACTIVITY_CLEAR_TOP
            if (cleanThreadId != null) {
                putExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID, cleanThreadId)
            }
        }
        val contentPending = PendingIntent.getActivity(
            activity,
            requestCode,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val builder = NotificationCompat.Builder(activity, BistreAgentService.COMPLETION_CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_bistre)
            .setContentTitle(title)
            .setContentText(body)
            .setPriority(
                if (isCritical) NotificationCompat.PRIORITY_HIGH else NotificationCompat.PRIORITY_DEFAULT,
            )
            .setAutoCancel(true)
            .setSilent(!playSound)
            .setContentIntent(contentPending)
        return runCatching {
            nm.notify(requestCode, builder.build())
            true
        }.getOrElse { err ->
            Log.w("Bistre", "Completion notification failed: ${err.message}. Check notification settings.")
            false
        }
    }

    internal fun notificationRequestCode(threadId: String?): Int {
        val clean = threadId?.trim()?.ifEmpty { null }
            ?: return BistreAgentService.COMPLETION_NOTIFICATION_ID
        return BistreAgentService.COMPLETION_NOTIFICATION_ID + 1 + (clean.hashCode() and 0x7FFF)
    }

    fun destroy() {
        lifecycleCoordinator.deliverSuccess(pendingTermuxPermResult, null)
        pendingTermuxPermResult = null
        lifecycleCoordinator.deliverSuccess(pendingNotifPermResult, null)
        pendingNotifPermResult = null
    }

    private fun openNotificationSettings() {
        val intent = Intent(Settings.ACTION_APP_NOTIFICATION_SETTINGS).apply {
            putExtra(Settings.EXTRA_APP_PACKAGE, activity.packageName)
        }
        runCatching { activity.startActivity(intent) }
    }
}
