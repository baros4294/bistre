//! Pure-Rust cron & interval schedule evaluator and SQLite `cron_jobs` polling engine
//! shared across desktop `bistre-daemon` and Android `WorkManager` recovery (Spec 04).

mod coordinator;
mod schedule;
mod tz;
mod worktree;

use std::path::PathBuf;
use std::sync::Arc;

use bistre_protocol::{BistreError, BistreResult, CronJobRecord, CronJobStatus, EngineEvent};
use bistre_storage::StorageHandle;
use tokio::sync::broadcast;

use crate::agent::RunApprovalPolicy;
use crate::{BoxFuture, InProcessEngine};

use coordinator::CRON_CLAIMS;
pub use coordinator::{
    ClaimedCronJob, CronClaimGuard, CronPollOutcome, cron_wake_epoch, cron_wake_notify,
    notify_cron_scheduler, poll_due_cron_jobs_with_next_due,
};
#[cfg(test)]
pub(crate) use coordinator::{CronRunOutcome, classify_run_for_cron};
#[cfg(not(test))]
use coordinator::{CronRunOutcome, classify_run_for_cron};
pub use schedule::{
    MisfireDecision, MisfirePolicy, compute_next_run_unix_ms, compute_next_run_unix_ms_in_tz,
    evaluate_misfire,
};
pub use worktree::{
    CRON_WORKTREE_DIR_PREFIX, CRON_WORKTREE_ROOT_NAME, CRON_WORKTREES_META_KEY,
    RegisteredCronWorktree, create_isolated_cron_worktree, cron_worktrees_root,
    is_positive_cron_worktree_path, load_registered_cron_worktrees, prune_completed_cron_worktrees,
    register_cron_worktree, save_registered_cron_worktrees,
};

/// Most completed cron-owned worktrees retained under `<data_dir>/scheduled_worktrees/cron-worktrees`.
pub const MAX_SCHEDULED_WORKTREES: usize = 8;

async fn prune_cron_worktrees_logged(
    storage: &Arc<StorageHandle>,
    data_dir: &std::path::Path,
    keep: usize,
    context: &str,
) {
    if let Err(err) = prune_completed_cron_worktrees(storage, data_dir, keep).await {
        tracing::warn!(key = err.key.as_key(), "{context}");
    }
}

async fn try_settle_cron_job(
    storage: &Arc<StorageHandle>,
    job_id: &str,
    claim_token: u64,
    thread_id: &str,
) -> bool {
    let storage_for_status = Arc::clone(storage);
    let (jid, tid) = (job_id.to_owned(), thread_id.to_owned());
    match crate::task_spawn::spawn_blocking_erased(move || {
        CRON_CLAIMS.settle_if_terminal(&storage_for_status, &jid, claim_token, &tid)
    })
    .await
    {
        Ok(settled) => settled,
        Err(err) => {
            tracing::warn!(%err, "cron settlement task join failed");
            false
        }
    }
}

impl InProcessEngine {
    /// Acquires a manual [`CronClaimGuard`] (rejecting overlaps with
    /// [`bistre_protocol::DiagnosticKey::RuntimeAlreadyRunning`]) and launches the job through
    /// the shared [`Self::start_claimed_run`] path (`3B D4-6`).
    pub fn start_scheduled_run(&self, job: CronJobRecord) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let job_id = job.id.clone();
            let guard = crate::off_worker::off_worker(&self.storage, move |s| {
                CRON_CLAIMS.try_acquire_manual(s, &job_id)
            })
            .await?;
            self.start_claimed_run(ClaimedCronJob::new(job, guard))
                .await
        })
    }

    /// Starts a cron job that already holds a [`CronClaimGuard`] (from scheduled polling or
    /// manual acquisition): creates a chat named after the job, prepares an isolated fail-closed
    /// cron worktree when `job.use_worktree` is true, starts the run, and transfers the guard to
    /// the completion watcher so failed starts, dropped futures, or terminal runs always release
    /// only the matching claim token (`3B D4-6`).
    pub fn start_claimed_run(
        &self,
        claimed: ClaimedCronJob,
    ) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let (job, guard) = claimed.into_parts();
            match self.start_claimed_run_inner(&job, guard).await {
                Ok(thread_id) => Ok(thread_id),
                Err(failed) => {
                    let (guard, created_thread_id, err) = *failed;
                    let run_id = created_thread_id.or_else(|| job.last_run_id.clone());
                    let status = CronJobStatus::Failed(Some(err.key.as_key().to_owned()));
                    if let Err(off_err) = crate::off_worker::off_worker(&self.storage, move |s| {
                        CRON_CLAIMS.settle_failed_start(s, &guard, run_id, status);
                        Ok(())
                    })
                    .await
                    {
                        tracing::warn!(
                            key = off_err.key.as_key(),
                            "could not record failed cron start status"
                        );
                    }
                    Err(err)
                }
            }
        })
    }

    async fn start_claimed_run_inner(
        &self,
        job: &CronJobRecord,
        guard: CronClaimGuard,
    ) -> Result<String, Box<(CronClaimGuard, Option<String>, BistreError)>> {
        let assistant = (!job.assistant_id.trim().is_empty()).then(|| job.assistant_id.clone());
        let thread = match self
            .create_thread(None, job.name.clone(), job.mode, None, assistant)
            .await
        {
            Ok(thread) => thread,
            Err(err) => return Err(Box::new((guard, None, err))),
        };
        let thread_id = thread.id.clone();
        let sandbox = if job.use_worktree {
            match self.prepare_cron_worktree(&job.id, &thread_id).await {
                Ok(path) => Some(path),
                Err(err) => return Err(Box::new((guard, Some(thread_id), err))),
            }
        } else {
            None
        };
        self.refresh_stale_mcp_tools();
        let job_id = job.id.clone();
        let claim_token = guard.claim_token();
        let tid = thread_id.clone();
        if let Err(err) = crate::off_worker::off_worker(&self.storage, move |s| {
            CRON_CLAIMS.record_started(s, job_id, claim_token, tid);
            Ok(())
        })
        .await
        {
            tracing::warn!(
                key = err.key.as_key(),
                "could not persist started cron run id"
            );
        }
        let events_rx = self.events_tx.subscribe();
        if let Err(err) = self
            .send_with_stored_attachments_inner(
                thread_id.clone(),
                None,
                job.prompt.clone(),
                Vec::new(),
                RunApprovalPolicy {
                    policy: job.unattended_policy,
                    sandbox,
                },
            )
            .await
        {
            return Err(Box::new((guard, Some(thread_id), err)));
        }
        self.spawn_cron_settlement_watcher(thread_id.clone(), guard, events_rx);
        Ok(thread_id)
    }

    fn spawn_cron_settlement_watcher(
        &self,
        thread_id: String,
        guard: CronClaimGuard,
        mut events_rx: broadcast::Receiver<crate::BroadcastEvent>,
    ) {
        let storage = Arc::clone(&self.storage);
        let data_dir = self.data_dir.clone();
        self.spawn_tracked_run_task(async move {
            let job_id = guard.job_id().to_owned();
            let claim_token = guard.claim_token();
            let mut settled = try_settle_cron_job(&storage, &job_id, claim_token, &thread_id).await;
            while !settled {
                match events_rx.recv().await {
                    Ok(ev)
                        if matches!(
                            ev.event(),
                            EngineEvent::RunStateChanged { run }
                                if run.thread_id == thread_id
                                    && matches!(
                                        classify_run_for_cron(run),
                                        CronRunOutcome::Settled(_)
                                    )
                        ) =>
                    {
                        settled =
                            try_settle_cron_job(&storage, &job_id, claim_token, &thread_id).await;
                    }
                    Ok(_) => {}
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        settled =
                            try_settle_cron_job(&storage, &job_id, claim_token, &thread_id).await;
                    }
                    Err(broadcast::error::RecvError::Closed) => {
                        let _settled =
                            try_settle_cron_job(&storage, &job_id, claim_token, &thread_id).await;
                        return;
                    }
                }
            }
            drop(guard);
            prune_cron_worktrees_logged(
                &storage,
                &data_dir,
                MAX_SCHEDULED_WORKTREES,
                "completed cron worktree pruning failed",
            )
            .await;
        });
    }

    /// Creates a fail-closed isolated cron worktree: missing workspace roots or git/copy
    /// failure returns an error instead of falling back to the live user workspace.
    async fn prepare_cron_worktree(&self, job_id: &str, thread_id: &str) -> BistreResult<PathBuf> {
        let tid = thread_id.to_owned();
        let roots = crate::off_worker::off_worker(&self.storage, move |storage| {
            Ok(crate::agent_context::workspace_roots_for(
                storage,
                Some(&tid),
            ))
        })
        .await?;
        let root = roots
            .into_iter()
            .next()
            .ok_or_else(|| crate::tool_spill::err_not_found("cron_workspace_root_missing"))?;
        prune_cron_worktrees_logged(
            &self.storage,
            &self.data_dir,
            MAX_SCHEDULED_WORKTREES.saturating_sub(1),
            "pre-run cron worktree pruning failed",
        )
        .await;
        create_isolated_cron_worktree(&self.storage, &self.data_dir, &root, job_id, thread_id).await
    }
}

#[cfg(test)]
#[path = "cron/cron_tests.rs"]
mod tests;

#[cfg(test)]
#[path = "cron/cron_dst_proptest_tests.rs"]
mod dst_proptests;
