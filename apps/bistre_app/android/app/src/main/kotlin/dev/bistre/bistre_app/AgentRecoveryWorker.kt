package dev.bistre.bistre_app

import android.Manifest
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.content.pm.ServiceInfo
import android.os.Build
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat
import androidx.work.CoroutineWorker
import androidx.work.ForegroundInfo
import androidx.work.WorkerParameters

/**
 * Expedited WorkManager worker scheduled when Android battery policies or FGS timeouts interrupt
 * an active durable Bistre run, nudging WAL reconciliation on resume.
 *
 * Retries up to [MAX_RETRY_ATTEMPTS] times when no Flutter power channel is attached
 * (`activePowerChannel == null`). Once the attempt cap is reached, posts a tap-to-resume
 * notification on [BistreAgentService.COMPLETION_CHANNEL_ID] and finishes cleanly so background
 * retries never loop indefinitely after [MainActivity] is destroyed.
 */
class AgentRecoveryWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun getForegroundInfo(): ForegroundInfo {
        BistreAgentService.ensureAgentChannel(applicationContext)
        val notification = NotificationCompat.Builder(applicationContext, BistreAgentService.CHANNEL_ID)
            .setSmallIcon(R.drawable.ic_stat_bistre)
            .setContentTitle(applicationContext.getString(R.string.agent_notif_title))
            .setContentText(applicationContext.getString(R.string.agent_notif_running_single))
            .setOngoing(true)
            .setOnlyAlertOnce(true)
            .build()
        val fgsType = if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.Q) {
            ServiceInfo.FOREGROUND_SERVICE_TYPE_DATA_SYNC
        } else {
            0
        }
        return ForegroundInfo(BistreAgentService.RECOVERY_NOTIFICATION_ID, notification, fgsType)
    }

    override suspend fun doWork(): Result {
        if (MainActivity.emitPowerEvent("did_resume")) {
            return Result.success()
        }
        if (runAttemptCount < MAX_RETRY_ATTEMPTS) {
            return Result.retry()
        }
        postPausedNotification()
        return Result.success()
    }

    private fun postPausedNotification() {
        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
            val granted = ContextCompat.checkSelfPermission(
                applicationContext,
                Manifest.permission.POST_NOTIFICATIONS,
            ) == PackageManager.PERMISSION_GRANTED
            if (!granted) return
        }
        val nm = NotificationManagerCompat.from(applicationContext)
        if (!nm.areNotificationsEnabled()) return
        BistreAgentService.ensureCompletionChannel(applicationContext)
        val openIntent = Intent(applicationContext, MainActivity::class.java).apply {
            flags = Intent.FLAG_ACTIVITY_NEW_TASK or
                Intent.FLAG_ACTIVITY_SINGLE_TOP or
                Intent.FLAG_ACTIVITY_CLEAR_TOP
        }
        val contentPending = PendingIntent.getActivity(
            applicationContext,
            PAUSED_NOTIFICATION_ID,
            openIntent,
            PendingIntent.FLAG_UPDATE_CURRENT or PendingIntent.FLAG_IMMUTABLE,
        )
        val notification = NotificationCompat.Builder(
            applicationContext,
            BistreAgentService.COMPLETION_CHANNEL_ID,
        )
            .setSmallIcon(R.drawable.ic_stat_bistre)
            .setContentTitle(applicationContext.getString(R.string.agent_notif_title))
            .setContentText(applicationContext.getString(R.string.agent_notif_paused_resume))
            .setAutoCancel(true)
            .setContentIntent(contentPending)
            .build()
        runCatching {
            nm.notify(PAUSED_NOTIFICATION_ID, notification)
        }.onFailure { err ->
            Log.w("Bistre", "AgentRecoveryWorker paused notification failed: ${err.message}")
        }
    }

    companion object {
        internal const val MAX_RETRY_ATTEMPTS = 3
        internal const val PAUSED_NOTIFICATION_ID = 4204
    }
}
