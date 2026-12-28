//! Pure-Rust cron & interval schedule evaluator and SQLite `cron_jobs` polling engine
//! shared across desktop `bistre-daemon` and Android `WorkManager` recovery (Spec 04).

mod schedule;
mod tz;
mod worktree;

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

use bistre_protocol::{BistreResult, CronJobRecord, EngineEvent, RunStatus, lock_or_recover};
use bistre_storage::StorageHandle;
use tokio::sync::{Notify, broadcast};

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
static CRON_WAKE_NOTIFY: LazyLock<Arc<Notify>> = LazyLock::new(|| Arc::new(Notify::new()));
static CRON_WAKE_EPOCH: AtomicU64 = AtomicU64::new(0);

type CronClaimKey = (PathBuf, String);

/// Process-wide lock-coherent claim and settlement coordinator keyed by `(db_path, job_id)`
/// preventing overlapping launches and split-brain SQLite/in-memory state (`3B D4-6`).
struct CronClaimCoordinator {
    claims: Mutex<HashMap<CronClaimKey, i64>>,
}

impl CronClaimCoordinator {
    fn new() -> Self {
        Self {
            claims: Mutex::new(HashMap::new()),
        }
    }

    fn key(storage: &StorageHandle, job_id: &str) -> CronClaimKey {
        (storage.db_path().to_path_buf(), job_id.to_owned())
    }

    fn release(&self, storage: &StorageHandle, job_id: &str) {
        let key = Self::key(storage, job_id);
        let _removed = lock_or_recover(&self.claims, "cron_claim").remove(&key);
    }

    fn record_started(&self, storage: &StorageHandle, job_id: String, thread_id: String) {
        let _claims = lock_or_recover(&self.claims, "cron_claim");
        persist_cron_run_state(
            storage,
            job_id,
            Some(thread_id),
            bistre_protocol::CronJobStatus::Started,
            "could not persist started cron run id",
        );
    }

    fn settle_failed_start(
        &self,
        storage: &StorageHandle,
        job_id: String,
        run_id: Option<String>,
        status: bistre_protocol::CronJobStatus,
    ) {
        let mut claims = lock_or_recover(&self.claims, "cron_claim");
        let _removed = claims.remove(&Self::key(storage, &job_id));
        persist_cron_run_state(
            storage,
            job_id,
            run_id,
            status,
            "could not record failed cron start status",
        );
    }

    fn settle_if_terminal(&self, storage: &StorageHandle, job_id: &str, thread_id: &str) -> bool {
        let mut claims = lock_or_recover(&self.claims, "cron_claim");
        let status = match storage.list_agent_runs(Some(thread_id), false, 1) {
            Ok(runs) => match runs.first().map(classify_run_for_cron) {
                Some(CronRunOutcome::Active) => return false,
                Some(CronRunOutcome::Settled(status)) => status,
                None => bistre_protocol::CronJobStatus::Failed(Some("run_missing".to_owned())),
            },
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "could not read cron run outcome");
                bistre_protocol::CronJobStatus::Failed(Some(err.key.as_key().to_owned()))
            }
        };
        let key = Self::key(storage, job_id);
        if !can_settle_job_row(storage, job_id, thread_id, &key, &mut claims) {
            return true;
        }
        let _removed = claims.remove(&key);
        persist_cron_run_state(
            storage,
            job_id.to_owned(),
            Some(thread_id.to_owned()),
            status,
            "could not persist terminal cron status",
        );
        true
    }

    fn poll_due(
        &self,
        storage: &StorageHandle,
        now_unix_ms: i64,
        policy: MisfirePolicy,
    ) -> BistreResult<CronPollOutcome> {
        let mut claims = lock_or_recover(&self.claims, "cron_claim");
        let mut all = storage.list_cron_jobs()?;
        let _reconciled = reconcile_cron_job_statuses_in_place(storage, &mut all, &mut claims)?;

        let db = storage.db_path().to_path_buf();
        let mut due_jobs = Vec::new();
        let mut next_due_ms: Option<i64> = None;

        for mut job in all {
            if !job.enabled {
                continue;
            }
            let next_due = if job.next_run_ms > now_unix_ms {
                Some(job.next_run_ms)
            } else {
                let claim_key = (db.clone(), job.id.clone());
                let already_running =
                    claims.contains_key(&claim_key) || is_inflight_status(&job.last_status);
                match evaluate_misfire(&job.schedule_expr, job.next_run_ms, now_unix_ms, policy) {
                    Ok(MisfireDecision::FireOnce { next_run_ms }) => {
                        let fire = !already_running;
                        job.next_run_ms = next_run_ms;
                        if fire {
                            job.last_status = bistre_protocol::CronJobStatus::Started;
                            job.last_run_id = None;
                        }
                        let updated = storage.upsert_cron_job(job)?;
                        let next = updated.enabled.then_some(updated.next_run_ms);
                        if fire {
                            let _prev = claims.insert(claim_key, now_unix_ms);
                            due_jobs.push(updated);
                        }
                        next
                    }
                    Err(err) => {
                        tracing::warn!(
                            key = err.key.as_key(),
                            detail = err.detail_code.as_deref().unwrap_or(""),
                            "cron job has an invalid schedule; turned off"
                        );
                        job.enabled = false;
                        job.last_status = bistre_protocol::CronJobStatus::InvalidSchedule;
                        let _removed = claims.remove(&claim_key);
                        let _disabled = storage.upsert_cron_job(job)?;
                        None
                    }
                }
            };
            if let Some(ms) = next_due {
                next_due_ms = Some(next_due_ms.map_or(ms, |cur| cur.min(ms)));
            }
        }
        Ok(CronPollOutcome {
            due_jobs,
            next_due_ms,
        })
    }

    #[cfg(test)]
    fn has_claim(&self, storage: &StorageHandle, job_id: &str) -> bool {
        let key = Self::key(storage, job_id);
        lock_or_recover(&self.claims, "cron_claim").contains_key(&key)
    }
}

static CRON_CLAIMS: LazyLock<CronClaimCoordinator> = LazyLock::new(CronClaimCoordinator::new);

/// Returns the shared wake `Notify` observed by the daemon cron scheduler loop (`D4-7`).
pub fn cron_wake_notify() -> Arc<Notify> {
    Arc::clone(&CRON_WAKE_NOTIFY)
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
    CRON_CLAIMS.release(storage, job_id);
}

#[derive(Debug, Clone, PartialEq, Eq)]
enum CronRunOutcome {
    Active,
    Settled(bistre_protocol::CronJobStatus),
}

fn classify_run_for_cron(run: &bistre_protocol::AgentRunRecord) -> CronRunOutcome {
    use bistre_protocol::CronJobStatus;
    let error_key = run
        .error_key
        .as_deref()
        .map(str::trim)
        .filter(|s| !s.is_empty());
    match run.status {
        RunStatus::Running
        | RunStatus::WaitingApproval
        | RunStatus::WaitingForTasks
        | RunStatus::BackoffWait
        | RunStatus::SleepPaused
        | RunStatus::IndeterminateHalt => CronRunOutcome::Active,
        RunStatus::Completed => CronRunOutcome::Settled(CronJobStatus::Completed),
        RunStatus::Cancelled => CronRunOutcome::Settled(CronJobStatus::Cancelled),
        RunStatus::Incomplete => CronRunOutcome::Settled(CronJobStatus::Failed(Some(
            error_key.unwrap_or("incomplete").to_owned(),
        ))),
        RunStatus::Interrupted => {
            CronRunOutcome::Settled(CronJobStatus::Interrupted(error_key.map(str::to_owned)))
        }
        RunStatus::Stopped => CronRunOutcome::Settled(CronJobStatus::Stopped),
        RunStatus::ReviewPending => CronRunOutcome::Settled(CronJobStatus::ReviewPending),
        RunStatus::ConflictPreserved => CronRunOutcome::Settled(CronJobStatus::ConflictPreserved),
        RunStatus::Failed => {
            CronRunOutcome::Settled(CronJobStatus::Failed(error_key.map(str::to_owned)))
        }
    }
}

fn is_inflight_status(status: &bistre_protocol::CronJobStatus) -> bool {
    status.is_inflight()
}

/// Result of a single-pass cron poll: claimed due jobs plus the earliest enabled `next_run_ms`.
#[derive(Debug, Clone)]
pub struct CronPollOutcome {
    pub due_jobs: Vec<CronJobRecord>,
    pub next_due_ms: Option<i64>,
}

fn can_settle_job_row(
    storage: &StorageHandle,
    job_id: &str,
    thread_id: &str,
    key: &CronClaimKey,
    claims: &mut HashMap<CronClaimKey, i64>,
) -> bool {
    let jobs = match storage.list_cron_jobs() {
        Ok(jobs) => jobs,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "could not read cron job before settlement"
            );
            return true;
        }
    };
    match jobs.iter().find(|job| job.id == job_id) {
        None => {
            let _removed = claims.remove(key);
            false
        }
        Some(job) if !is_inflight_status(&job.last_status) => {
            let _removed = claims.remove(key);
            false
        }
        Some(job) if job.last_run_id.as_deref() != Some(thread_id) => false,
        Some(_) => true,
    }
}

fn reconcile_cron_job_statuses_in_place(
    storage: &StorageHandle,
    jobs: &mut [CronJobRecord],
    claims: &mut HashMap<CronClaimKey, i64>,
) -> BistreResult<u32> {
    let db = storage.db_path();
    let mut transitioned = 0_u32;
    let mut active_inflight_ids = HashSet::new();
    for job in jobs {
        if !is_inflight_status(&job.last_status) {
            continue;
        }
        let key = (db.to_path_buf(), job.id.clone());
        let next_status = match job.last_run_id.as_deref() {
            Some(thread_id) => {
                let latest = storage.list_agent_runs(Some(thread_id), false, 1)?;
                match latest.first().map(classify_run_for_cron) {
                    Some(CronRunOutcome::Active) => None,
                    Some(CronRunOutcome::Settled(status)) => Some(status),
                    None if claims.contains_key(&key) => None,
                    None => Some(bistre_protocol::CronJobStatus::Failed(Some(
                        "run_missing".to_owned(),
                    ))),
                }
            }
            None if claims.contains_key(&key) => None,
            None => Some(bistre_protocol::CronJobStatus::Failed(Some(
                "interrupted".to_owned(),
            ))),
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
        } else if job.enabled {
            let _inserted = active_inflight_ids.insert(job.id.clone());
        }
    }
    claims.retain(|(claim_db, job_id), _| {
        claim_db.as_path() != db || active_inflight_ids.contains(job_id)
    });
    Ok(transitioned)
}

fn persist_cron_run_state(
    storage: &StorageHandle,
    job_id: String,
    run_id: Option<String>,
    status: bistre_protocol::CronJobStatus,
    context: &str,
) {
    if let Err(err) = storage.update_cron_job_run_state(job_id, run_id, status) {
        tracing::warn!(key = err.key.as_key(), "{context}");
    }
}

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

async fn try_settle_cron_job(storage: &Arc<StorageHandle>, job_id: &str, thread_id: &str) -> bool {
    let storage_for_status = Arc::clone(storage);
    let (jid, tid) = (job_id.to_owned(), thread_id.to_owned());
    match crate::task_spawn::spawn_blocking_erased(move || {
        CRON_CLAIMS.settle_if_terminal(&storage_for_status, &jid, &tid)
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

/// Polls and atomically claims due cron jobs under [`MisfirePolicy::CoalesceOne`], returning
/// both the claimed jobs and the earliest enabled `next_run_ms` from a single `list_cron_jobs` pass.
pub fn poll_due_cron_jobs_with_next_due(
    storage: &StorageHandle,
    now_unix_ms: i64,
) -> BistreResult<CronPollOutcome> {
    CRON_CLAIMS.poll_due(storage, now_unix_ms, MisfirePolicy::CoalesceOne)
}

impl InProcessEngine {
    /// Starts the run a due job asks for: creates a chat named after the job, prepares an
    /// isolated fail-closed cron worktree when `job.use_worktree` is true, starts
    /// the run, and ensures terminal async completion or failure always transitions `last_status`
    /// out of `"started"` (`3B D4-6`).
    pub fn start_scheduled_run(&self, job: CronJobRecord) -> BoxFuture<'_, BistreResult<String>> {
        Box::pin(async move {
            let outcome = self.start_scheduled_run_inner(&job).await;
            match outcome {
                Ok(thread_id) => Ok(thread_id),
                Err(err) => {
                    let job_id = job.id.clone();
                    let run_id = job.last_run_id.clone();
                    let status =
                        bistre_protocol::CronJobStatus::Failed(Some(err.key.as_key().to_owned()));
                    if let Err(off_err) = crate::off_worker::off_worker(&self.storage, move |s| {
                        CRON_CLAIMS.settle_failed_start(s, job_id, run_id, status);
                        Ok(())
                    })
                    .await
                    {
                        tracing::warn!(
                            key = off_err.key.as_key(),
                            "could not record failed cron start status"
                        );
                        CRON_CLAIMS.release(&self.storage, &job.id);
                    }
                    Err(err)
                }
            }
        })
    }

    async fn start_scheduled_run_inner(&self, job: &CronJobRecord) -> BistreResult<String> {
        let assistant = (!job.assistant_id.trim().is_empty()).then(|| job.assistant_id.clone());
        let thread = self
            .create_thread(None, job.name.clone(), job.mode, None, assistant)
            .await?;
        let sandbox = if job.use_worktree {
            Some(self.prepare_cron_worktree(&job.id, &thread.id).await?)
        } else {
            None
        };
        self.refresh_stale_mcp_tools();
        let job_id = job.id.clone();
        let tid = thread.id.clone();
        if let Err(err) = crate::off_worker::off_worker(&self.storage, move |s| {
            CRON_CLAIMS.record_started(s, job_id, tid);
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
        self.send_with_stored_attachments_inner(
            thread.id.clone(),
            None,
            job.prompt.clone(),
            Vec::new(),
            RunApprovalPolicy {
                policy: job.unattended_policy,
                sandbox,
            },
        )
        .await?;
        self.spawn_cron_settlement_watcher(job.id.clone(), thread.id.clone(), events_rx);
        Ok(thread.id)
    }

    fn spawn_cron_settlement_watcher(
        &self,
        job_id: String,
        thread_id: String,
        mut events_rx: broadcast::Receiver<EngineEvent>,
    ) {
        let storage = Arc::clone(&self.storage);
        let data_dir = self.data_dir.clone();
        self.spawn_tracked_run_task(async move {
            let mut settled = try_settle_cron_job(&storage, &job_id, &thread_id).await;
            while !settled {
                match events_rx.recv().await {
                    Ok(EngineEvent::RunStateChanged { run })
                        if run.thread_id == thread_id
                            && matches!(
                                classify_run_for_cron(&run),
                                CronRunOutcome::Settled(_)
                            ) =>
                    {
                        settled = try_settle_cron_job(&storage, &job_id, &thread_id).await;
                    }
                    Ok(_) => {}
                    Err(broadcast::error::RecvError::Lagged(_)) => {
                        settled = try_settle_cron_job(&storage, &job_id, &thread_id).await;
                    }
                    Err(broadcast::error::RecvError::Closed) => return,
                }
            }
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
