//! Process-wide lock-coherent claim coordinator, wakeup notifier, and SQLite cron polling engine.

use std::collections::{HashMap, HashSet};
use std::path::PathBuf;
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, LazyLock, Mutex};

use bistre_protocol::{BistreResult, CronJobRecord, CronJobStatus, RunStatus, lock_or_recover};
use bistre_storage::StorageHandle;
use tokio::sync::Notify;

use super::schedule::{MisfireDecision, MisfirePolicy, evaluate_misfire};

/// Shared notification woken immediately on cron job upserts and OS power-resume events (`D4-7`).
static CRON_WAKE_NOTIFY: LazyLock<Arc<Notify>> = LazyLock::new(|| Arc::new(Notify::new()));
static CRON_WAKE_EPOCH: AtomicU64 = AtomicU64::new(0);

type CronClaimKey = (PathBuf, String);

/// Result of a single-pass cron poll: claimed due jobs plus the earliest enabled `next_run_ms`.
#[derive(Debug, Clone)]
pub struct CronPollOutcome {
    pub due_jobs: Vec<CronJobRecord>,
    pub next_due_ms: Option<i64>,
}

#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) enum CronRunOutcome {
    Active,
    Settled(CronJobStatus),
}

/// Process-wide lock-coherent claim and settlement coordinator keyed by `(db_path, job_id)`
/// preventing overlapping launches and split-brain SQLite/in-memory state (`3B D4-6`).
pub(super) struct CronClaimCoordinator {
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

    pub(super) fn release(&self, storage: &StorageHandle, job_id: &str) {
        let key = Self::key(storage, job_id);
        let _removed = lock_or_recover(&self.claims, "cron_claim").remove(&key);
    }

    pub(super) fn record_started(
        &self,
        storage: &StorageHandle,
        job_id: String,
        thread_id: String,
    ) {
        let _claims = lock_or_recover(&self.claims, "cron_claim");
        persist_cron_run_state(
            storage,
            job_id,
            Some(thread_id),
            CronJobStatus::Started,
            "could not persist started cron run id",
        );
    }

    pub(super) fn settle_failed_start(
        &self,
        storage: &StorageHandle,
        job_id: String,
        run_id: Option<String>,
        status: CronJobStatus,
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

    pub(super) fn settle_if_terminal(
        &self,
        storage: &StorageHandle,
        job_id: &str,
        thread_id: &str,
    ) -> bool {
        let mut claims = lock_or_recover(&self.claims, "cron_claim");
        let status = match storage.list_agent_runs(Some(thread_id), false, 1) {
            Ok(runs) => match runs.first().map(classify_run_for_cron) {
                Some(CronRunOutcome::Active) => return false,
                Some(CronRunOutcome::Settled(status)) => status,
                None => CronJobStatus::Failed(Some("run_missing".to_owned())),
            },
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "could not read cron run outcome");
                CronJobStatus::Failed(Some(err.key.as_key().to_owned()))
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

    pub(super) fn poll_due(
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
                            job.last_status = CronJobStatus::Started;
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
                        job.last_status = CronJobStatus::InvalidSchedule;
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
    pub(super) fn has_claim(&self, storage: &StorageHandle, job_id: &str) -> bool {
        let key = Self::key(storage, job_id);
        lock_or_recover(&self.claims, "cron_claim").contains_key(&key)
    }
}

pub(super) static CRON_CLAIMS: LazyLock<CronClaimCoordinator> =
    LazyLock::new(CronClaimCoordinator::new);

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

/// Polls and atomically claims due cron jobs under [`MisfirePolicy::CoalesceOne`], returning
/// both the claimed jobs and the earliest enabled `next_run_ms` from a single `list_cron_jobs` pass.
pub fn poll_due_cron_jobs_with_next_due(
    storage: &StorageHandle,
    now_unix_ms: i64,
) -> BistreResult<CronPollOutcome> {
    CRON_CLAIMS.poll_due(storage, now_unix_ms, MisfirePolicy::CoalesceOne)
}

pub(crate) fn classify_run_for_cron(run: &bistre_protocol::AgentRunRecord) -> CronRunOutcome {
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

fn is_inflight_status(status: &CronJobStatus) -> bool {
    status.is_inflight()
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
                    None => Some(CronJobStatus::Failed(Some("run_missing".to_owned()))),
                }
            }
            None if claims.contains_key(&key) => None,
            None => Some(CronJobStatus::Failed(Some("interrupted".to_owned()))),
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
    status: CronJobStatus,
    context: &str,
) {
    if let Err(err) = storage.update_cron_job_run_state(job_id, run_id, status) {
        tracing::warn!(key = err.key.as_key(), "{context}");
    }
}
