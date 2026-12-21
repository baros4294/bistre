//! Pure-Rust cron & interval schedule evaluator and SQLite `cron_jobs` polling engine
//! shared across desktop `bistre-daemon` and Android `WorkManager` recovery (Spec 04).

mod schedule;
mod tz;
mod worktree;

use std::collections::HashMap;
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex, OnceLock};

use bistre_protocol::{
    BistreError, BistreResult, CronJobRecord, DiagnosticKey, RunStatus, lock_or_recover,
};
use bistre_storage::StorageHandle;
use tokio::sync::Notify;

use crate::agent::RunApprovalPolicy;
use crate::{BoxFuture, InProcessEngine};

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

/// Shared notification woken immediately on cron job upserts and OS power-resume events (`D4-7`).
static CRON_WAKE_NOTIFY: OnceLock<Arc<Notify>> = OnceLock::new();
static CRON_WAKE_EPOCH: AtomicU64 = AtomicU64::new(0);

/// Process-wide atomic claim guard keyed by `(db_path, job_id)` preventing overlapping launches
/// of a slow cron job (`3B D4-6`).
static CRON_CLAIM_GUARD: LazyLock<Mutex<HashMap<(PathBuf, String), i64>>> =
    LazyLock::new(|| Mutex::new(HashMap::new()));

/// Returns the shared wake `Notify` observed by the daemon cron scheduler loop (`D4-7`).
pub fn cron_wake_notify() -> Arc<Notify> {
    Arc::clone(CRON_WAKE_NOTIFY.get_or_init(|| Arc::new(Notify::new())))
}

/// Monotonic wake counter incremented on every [`notify_cron_scheduler`] call so loops never lose
/// a wake notification sent while running due jobs.
pub fn cron_wake_epoch() -> u64 {
    CRON_WAKE_EPOCH.load(Ordering::Acquire)
}

/// Immediately wakes any waiting cron scheduler loop (call on job upsert/delete and OS resume).
pub fn notify_cron_scheduler() {
    CRON_WAKE_EPOCH.fetch_add(1, Ordering::AcqRel);
    cron_wake_notify().notify_waiters();
}

/// Releases an in-memory overlap claim for `(storage, job_id)` after launch failure or completion.
pub fn release_cron_claim(storage: &StorageHandle, job_id: &str) {
    let key = (storage.db_path().to_path_buf(), job_id.to_owned());
    let _removed = lock_or_recover(&CRON_CLAIM_GUARD, "cron_claim").remove(&key);
}

fn is_active_run_status(status: RunStatus) -> bool {
    matches!(
        status,
        RunStatus::Running
            | RunStatus::WaitingApproval
            | RunStatus::WaitingForTasks
            | RunStatus::BackoffWait
            | RunStatus::SleepPaused
            | RunStatus::IndeterminateHalt
    )
}

fn terminal_cron_status_for_run(run: &bistre_protocol::AgentRunRecord) -> String {
    match run.status {
        RunStatus::Completed => "completed".to_owned(),
        RunStatus::Cancelled => "cancelled".to_owned(),
        RunStatus::Incomplete => "failed:incomplete".to_owned(),
        RunStatus::Failed => match run
            .error_key
            .as_deref()
            .map(str::trim)
            .filter(|s| !s.is_empty())
        {
            Some(key) => format!("failed:{key}"),
            None => "failed".to_owned(),
        },
        _ => "started".to_owned(),
    }
}

fn is_inflight_status(status: &str) -> bool {
    matches!(status, "started" | "triggered")
}

/// Result of a single-pass cron poll: claimed due jobs plus the earliest enabled `next_run_ms`.
#[derive(Debug, Clone)]
pub struct CronPollOutcome {
    pub due_jobs: Vec<CronJobRecord>,
    pub next_due_ms: Option<i64>,
}

/// Reconciles durable `cron_jobs` rows stuck in `"started"`/`"triggered"` once their backing
/// `agent_runs` row has reached a terminal state (completed, failed, cancelled, or interrupted).
pub fn reconcile_cron_job_statuses(storage: &StorageHandle) -> BistreResult<u32> {
    let mut guard = lock_or_recover(&CRON_CLAIM_GUARD, "cron_claim");
    let mut jobs = storage.list_cron_jobs()?;
    reconcile_cron_job_statuses_in_place(storage, &mut jobs, &mut guard)
}

fn reconcile_cron_job_statuses_in_place(
    storage: &StorageHandle,
    jobs: &mut [CronJobRecord],
    claims: &mut HashMap<(PathBuf, String), i64>,
) -> BistreResult<u32> {
    let db = storage.db_path().to_path_buf();
    let mut transitioned = 0_u32;
    for job in jobs {
        if !is_inflight_status(&job.last_status) {
            continue;
        }
        let key = (db.clone(), job.id.clone());
        let next_status = match job.last_run_id.as_deref() {
            Some(thread_id) => {
                let latest = storage.list_agent_runs(Some(thread_id), false, 1)?;
                match latest.first() {
                    Some(run) if is_active_run_status(run.status) => None,
                    Some(run) => Some(terminal_cron_status_for_run(run)),
                    None if claims.contains_key(&key) => None,
                    None => Some("failed:run_missing".to_owned()),
                }
            }
            None if claims.contains_key(&key) => None,
            None => Some("failed:interrupted".to_owned()),
        };
        if let Some(status) = next_status {
            storage.update_cron_job_run_state(
                job.id.clone(),
                job.last_run_id.clone(),
                status.clone(),
            )?;
            job.last_status = status;
            let _removed = claims.remove(&key);
            transitioned = transitioned.saturating_add(1);
        }
    }
    Ok(transitioned)
}

fn reconcile_single_cron_job(storage: &StorageHandle, job_id: &str, thread_id: &str) {
    let status = match storage.list_agent_runs(Some(thread_id), false, 1) {
        Ok(runs) => match runs.first() {
            Some(run) if !is_active_run_status(run.status) => terminal_cron_status_for_run(run),
            Some(_) => "failed:run_did_not_settle".to_owned(),
            None => "failed:run_missing".to_owned(),
        },
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "could not read cron run outcome");
            format!("failed:{}", err.key.as_key())
        }
    };
    if let Err(err) =
        storage.update_cron_job_run_state(job_id.to_owned(), Some(thread_id.to_owned()), status)
    {
        tracing::warn!(
            key = err.key.as_key(),
            "could not persist terminal cron status"
        );
    }
    release_cron_claim(storage, job_id);
}

/// Polls and atomically claims all enabled `cron_jobs` due at or before `now_unix_ms` using
/// [`MisfirePolicy::CoalesceOne`] and a strict non-overlap claim guard (`3B D4-6`, `D4-7`).
pub fn poll_due_cron_jobs(
    storage: &StorageHandle,
    now_unix_ms: i64,
) -> BistreResult<Vec<CronJobRecord>> {
    poll_due_cron_jobs_with_misfire(storage, now_unix_ms, MisfirePolicy::CoalesceOne)
}

/// Polls and atomically claims due cron jobs under [`MisfirePolicy::CoalesceOne`], returning
/// both the claimed jobs and the earliest enabled `next_run_ms` from a single `list_cron_jobs` pass.
pub fn poll_due_cron_jobs_with_next_due(
    storage: &StorageHandle,
    now_unix_ms: i64,
) -> BistreResult<CronPollOutcome> {
    poll_due_cron_jobs_with_misfire_inner(storage, now_unix_ms, MisfirePolicy::CoalesceOne)
}

/// Polls and atomically claims due cron jobs under an explicit [`MisfirePolicy`].
/// A job whose prior run is still active or claimed NEVER launches an overlapping second run.
pub fn poll_due_cron_jobs_with_misfire(
    storage: &StorageHandle,
    now_unix_ms: i64,
    policy: MisfirePolicy,
) -> BistreResult<Vec<CronJobRecord>> {
    Ok(poll_due_cron_jobs_with_misfire_inner(storage, now_unix_ms, policy)?.due_jobs)
}

fn process_due_cron_job(
    storage: &StorageHandle,
    db: &std::path::Path,
    claims: &mut HashMap<(PathBuf, String), i64>,
    mut job: CronJobRecord,
    now_unix_ms: i64,
    policy: MisfirePolicy,
) -> BistreResult<(Option<CronJobRecord>, Option<i64>)> {
    let claim_key = (db.to_path_buf(), job.id.clone());
    let already_running = claims.contains_key(&claim_key) || is_inflight_status(&job.last_status);
    match evaluate_misfire(&job.schedule_expr, job.next_run_ms, now_unix_ms, policy) {
        Ok(decision) => {
            let next_ms = match decision {
                MisfireDecision::FireOnce { next_run_ms }
                | MisfireDecision::SkipAndAdvance { next_run_ms } => next_run_ms,
            };
            if already_running {
                // Never overlap a running job; advance next_run_ms past now cleanly.
                job.next_run_ms = next_ms;
                let updated = storage.upsert_cron_job(job)?;
                return Ok((None, updated.enabled.then_some(updated.next_run_ms)));
            }
            match decision {
                MisfireDecision::SkipAndAdvance { .. } => {
                    job.next_run_ms = next_ms;
                    let updated = storage.upsert_cron_job(job)?;
                    Ok((None, updated.enabled.then_some(updated.next_run_ms)))
                }
                MisfireDecision::FireOnce { .. } => {
                    job.next_run_ms = next_ms;
                    "started".clone_into(&mut job.last_status);
                    let claimed = storage.upsert_cron_job(job)?;
                    let next_due = claimed.enabled.then_some(claimed.next_run_ms);
                    claims.insert(claim_key, now_unix_ms);
                    Ok((Some(claimed), next_due))
                }
            }
        }
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or(""),
                "cron job has an invalid schedule; turned off"
            );
            job.enabled = false;
            "invalid_schedule".clone_into(&mut job.last_status);
            let _disabled = storage.upsert_cron_job(job)?;
            Ok((None, None))
        }
    }
}

fn poll_due_cron_jobs_with_misfire_inner(
    storage: &StorageHandle,
    now_unix_ms: i64,
    policy: MisfirePolicy,
) -> BistreResult<CronPollOutcome> {
    let mut claims = lock_or_recover(&CRON_CLAIM_GUARD, "cron_claim");
    let mut all = storage.list_cron_jobs()?;
    let _reconciled = reconcile_cron_job_statuses_in_place(storage, &mut all, &mut claims)?;

    let db = storage.db_path().to_path_buf();
    let mut due_jobs = Vec::new();
    let mut next_due_ms: Option<i64> = None;
    let mut record_next = |candidate: Option<i64>| {
        if let Some(ms) = candidate {
            next_due_ms = Some(next_due_ms.map_or(ms, |cur| cur.min(ms)));
        }
    };

    for job in all {
        if !job.enabled {
            continue;
        }
        if job.next_run_ms > now_unix_ms {
            record_next(Some(job.next_run_ms));
            continue;
        }
        let (claimed, next_due) =
            process_due_cron_job(storage, &db, &mut claims, job, now_unix_ms, policy)?;
        record_next(next_due);
        if let Some(claimed_job) = claimed {
            due_jobs.push(claimed_job);
        }
    }
    Ok(CronPollOutcome {
        due_jobs,
        next_due_ms,
    })
}

impl InProcessEngine {
    /// Starts the run a due job asks for: creates a chat named after the job, prepares an
    /// isolated fail-closed cron worktree when `job.use_worktree` is true (`A-137`), starts
    /// the run, and ensures terminal async completion or failure always transitions `last_status`
    /// out of `"started"` (`3B D4-6`).
    pub fn start_scheduled_run(&self, job: CronJobRecord) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let outcome = self.start_scheduled_run_inner(&job).await;
            match outcome {
                Ok(thread_id) => Ok(thread_id),
                Err(err) => {
                    let failed_status = format!("failed:{}", err.key.as_key());
                    if let Err(save_err) = self.storage.update_cron_job_run_state(
                        job.id.clone(),
                        job.last_run_id.clone(),
                        failed_status,
                    ) {
                        tracing::warn!(
                            key = save_err.key.as_key(),
                            "could not record failed cron start status"
                        );
                    }
                    release_cron_claim(&self.storage, &job.id);
                    Err(err)
                }
            }
        })
    }

    async fn start_scheduled_run_inner(&self, job: &CronJobRecord) -> BistreResult<String> {
        let assistant = (!job.assistant_id.trim().is_empty()).then(|| job.assistant_id.clone());
        let project = self.storage.get_project(&job.workspace_id)?.map(|p| p.id);
        let thread = self
            .create_thread(project, job.name.clone(), job.mode, None, assistant)
            .await?;
        let sandbox = if job.use_worktree {
            Some(self.prepare_cron_worktree(&job.id, &thread.id).await?)
        } else {
            None
        };
        self.refresh_stale_mcp_tools();
        if let Err(err) = self.storage.update_cron_job_run_state(
            job.id.clone(),
            Some(thread.id.clone()),
            "started".to_owned(),
        ) {
            tracing::warn!(
                key = err.key.as_key(),
                "could not persist started cron run id"
            );
        }
        self.send_with_stored_attachments_inner(
            thread.id.clone(),
            None,
            &job.prompt,
            &[],
            RunApprovalPolicy {
                policy: job.unattended_policy,
                sandbox,
            },
        )?;
        self.spawn_cron_completion_watcher(job.id.clone(), thread.id.clone());
        Ok(thread.id)
    }

    fn spawn_cron_completion_watcher(&self, job_id: String, thread_id: String) {
        let done_rx = lock_or_recover(&self.run_done, "run_done")
            .get(&thread_id)
            .cloned();
        let storage = Arc::clone(&self.storage);
        let data_dir = self.data_dir.clone();
        tokio::spawn(async move {
            if let Some(mut rx) = done_rx
                && rx.wait_for(|done| *done).await.is_err()
            {
                tracing::debug!("cron run_done watch sender dropped before completion signal");
            }
            let storage_for_status = Arc::clone(&storage);
            let jid = job_id.clone();
            let tid = thread_id.clone();
            if tokio::task::spawn_blocking(move || {
                reconcile_single_cron_job(&storage_for_status, &jid, &tid);
            })
            .await
            .is_err()
            {
                tracing::warn!("cron completion status reconciliation task failed");
                release_cron_claim(&storage, &job_id);
            }
            if let Err(err) =
                prune_completed_cron_worktrees(&storage, &data_dir, MAX_SCHEDULED_WORKTREES).await
            {
                tracing::warn!(
                    key = err.key.as_key(),
                    "completed cron worktree pruning failed"
                );
            }
        });
    }

    /// Creates a fail-closed isolated cron worktree (`A-137`): missing workspace roots or git/copy
    /// failure returns an error instead of falling back to the live user workspace.
    async fn prepare_cron_worktree(&self, job_id: &str, thread_id: &str) -> BistreResult<PathBuf> {
        let roots = crate::projects::workspace_roots_for(&self.storage, Some(thread_id))?;
        let root = roots.into_iter().next().ok_or_else(|| {
            BistreError::with_detail(
                DiagnosticKey::StorageNotFound,
                "cron_workspace_root_missing",
            )
        })?;
        if let Err(err) = prune_completed_cron_worktrees(
            &self.storage,
            &self.data_dir,
            MAX_SCHEDULED_WORKTREES.saturating_sub(1),
        )
        .await
        {
            tracing::warn!(
                key = err.key.as_key(),
                "pre-run cron worktree pruning failed"
            );
        }
        create_isolated_cron_worktree(&self.storage, &self.data_dir, &root, job_id, thread_id).await
    }
}

#[cfg(test)]
#[path = "cron/cron_tests.rs"]
mod tests;
