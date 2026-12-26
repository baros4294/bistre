package dev.bistre.bistre_app

import android.Manifest
import android.app.PendingIntent
import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.PersistableBundle
import android.util.Log
import androidx.core.app.NotificationCompat
import androidx.core.app.NotificationManagerCompat
import androidx.core.content.ContextCompat

/**
 * Platform [JobService] scheduled via [JobScheduler] when Android battery policies or FGS timeouts
 * interrupt an active durable Bistre run, nudging WAL reconciliation on resume without WorkManager.
 *
 * Retries up to [MAX_RETRY_ATTEMPTS] times when no Flutter power channel is attached
 * (`activePowerChannel == null`). Once the attempt cap is reached, posts a tap-to-resume
 * notification on [BistreAgentService.COMPLETION_CHANNEL_ID] and finishes cleanly so background
 * retries never loop indefinitely after [MainActivity] is destroyed.
 */
class AgentRecoveryJobService : JobService() {

    override fun onStartJob(params: JobParameters?): Boolean {
        val attempt = params?.extras?.getInt(EXTRA_ATTEMPT, 0) ?: 0
        handleRecoveryAttempt(attempt)
        if (params != null) {
            jobFinished(params, false)
        }
        return false
    }

    override fun onStopJob(params: JobParameters?): Boolean = false

    internal fun handleRecoveryAttempt(attempt: Int): Boolean {
        if (MainActivity.emitPowerEvent("did_resume")) {
            return true
        }
        if (attempt < MAX_RETRY_ATTEMPTS) {
            schedule(applicationContext, attempt + 1)
            return false
        }
        postPausedNotification()
        return true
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
            Log.w("Bistre", "AgentRecoveryJobService paused notification failed: ${err.message}")
        }
    }

    companion object {
        internal const val JOB_ID = 4203
        internal const val MAX_RETRY_ATTEMPTS = 3
        internal const val PAUSED_NOTIFICATION_ID = 4204
        internal const val EXTRA_ATTEMPT = "attempt"
        internal const val RETRY_BACKOFF_MS = 15_000L

        fun schedule(context: Context, attempt: Int = 0): Boolean {
            val appContext = context.applicationContext
            val scheduler = appContext.getSystemService(Context.JOB_SCHEDULER_SERVICE) as? JobScheduler
                ?: return false
            val extras = PersistableBundle().apply {
                putInt(EXTRA_ATTEMPT, attempt)
            }
            val builder = JobInfo.Builder(
                JOB_ID,
                ComponentName(appContext, AgentRecoveryJobService::class.java),
            )
                .setExtras(extras)
                .setRequiredNetworkType(JobInfo.NETWORK_TYPE_NONE)
            if (attempt == 0 && Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) {
                builder.setExpedited(true)
            } else if (attempt > 0) {
                builder.setMinimumLatency(RETRY_BACKOFF_MS * attempt)
            }
            return scheduler.schedule(builder.build()) == JobScheduler.RESULT_SUCCESS
        }
    }
}
