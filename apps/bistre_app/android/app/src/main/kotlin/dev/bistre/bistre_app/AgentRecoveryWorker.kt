package dev.bistre.bistre_app

import android.content.Context
import androidx.work.CoroutineWorker
import androidx.work.WorkerParameters

/**
 * Expedited WorkManager worker scheduled when Android battery policies or FGS timeouts interrupt
 * an active durable Bistre run, nudging WAL reconciliation on resume.
 *
 * Returns [Result.retry] whenever no Flutter power channel is attached (`activePowerChannel == null`)
 * so interrupted runs are never silently stranded.
 */
class AgentRecoveryWorker(
    appContext: Context,
    params: WorkerParameters,
) : CoroutineWorker(appContext, params) {

    override suspend fun doWork(): Result {
        if (!MainActivity.emitPowerEvent("did_resume")) {
            return Result.retry()
        }
        return Result.success()
    }
}
