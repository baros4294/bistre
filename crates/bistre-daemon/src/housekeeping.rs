//! Event-driven daemon housekeeping: fires due cron jobs, prunes completed cron-owned worktrees,
//! and handles idle shutdown without blocking the 2-worker Tokio runtime on SQLite I/O.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_core::daemon_serve::AttachedApps;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, EngineEvent};
use tokio::sync::{Notify, watch};

pub(crate) fn default_data_dir() -> BistreResult<PathBuf> {
    let env_path = |key: &str| {
        std::env::var_os(key)
            .filter(|v| !v.is_empty())
            .map(PathBuf::from)
    };
    #[cfg(windows)]
    if let Some(dir) = env_path("LOCALAPPDATA")
        .map(|p| p.join("Bistre").join("data"))
        .or_else(|| env_path("USERPROFILE").map(|p| p.join("AppData\\Local\\Bistre\\data")))
    {
        return Ok(dir);
    }
    #[cfg(not(windows))]
    if let Some(dir) = env_path("XDG_DATA_HOME")
        .map(|p| p.join("bistre"))
        .or_else(|| env_path("HOME").map(|p| p.join(".local/share/bistre")))
    {
        return Ok(dir);
    }
    Err(BistreError::with_detail(
        DiagnosticKey::InvalidInput,
        "daemon_data_dir_unresolved",
    ))
}

/// Longest the daemon sleeps before re-reading cron schedules (the app process may edit them).
pub(crate) const MAX_SCHEDULE_SLEEP: Duration = Duration::from_secs(300);
/// How long an active-scoped daemon waits, with the window closed and no work, before exiting.
pub(crate) const IDLE_EXIT_GRACE: Duration = Duration::from_secs(10);
/// Shortest housekeeping sleep: a due job that could not be advanced never makes the loop spin.
pub(crate) const MIN_SCHEDULE_SLEEP: Duration = Duration::from_secs(1);

pub(crate) fn unix_now_ms() -> i64 {
    std::time::SystemTime::now()
        .duration_since(std::time::UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
}

/// Why the housekeeping loop woke up.
enum Wake {
    Deadline,
    Event,
    Closed,
}

/// How long the housekeeping sleeps: until the next cron deadline, within
/// [`MIN_SCHEDULE_SLEEP`]..=[`MAX_SCHEDULE_SLEEP`] (and [`IDLE_EXIT_GRACE`] when idle).
pub(crate) fn housekeeping_wait(until_cron: Duration, idle: bool) -> Duration {
    let cap = if idle {
        MAX_SCHEDULE_SLEEP.min(IDLE_EXIT_GRACE)
    } else {
        MAX_SCHEDULE_SLEEP
    };
    until_cron.clamp(MIN_SCHEDULE_SLEEP, cap)
}

/// Events that change whether work is running (and so the idle exit); deltas do not.
pub(crate) const fn wakes_housekeeping(event: &EngineEvent) -> bool {
    matches!(
        event,
        EngineEvent::RunStarted { .. }
            | EngineEvent::RunFinished { .. }
            | EngineEvent::RunStateChanged { .. }
    )
}

/// Earliest `next_run_ms` among enabled cron jobs.
fn next_cron_due_ms(engine: &InProcessEngine) -> Option<i64> {
    match engine.storage().list_cron_jobs() {
        Ok(jobs) => jobs
            .iter()
            .filter(|j| j.enabled)
            .map(|j| j.next_run_ms)
            .min(),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "reading cron schedules failed");
            None
        }
    }
}

/// Whether an active-scoped daemon has nothing to stay for: no app is attached, no Linux tray icon
/// is active, and either no work is live or the user turned off "keep running while a run is
/// active". Unreadable settings keep it running (the default), so a broken file never ends a run.
pub(crate) fn is_idle(
    engine: &InProcessEngine,
    apps: &AttachedApps,
    active_scoped: bool,
    tray_active: bool,
) -> bool {
    if !active_scoped || apps.any() || tray_active {
        return false;
    }
    if engine.active_work_count() == 0 {
        return true;
    }
    match engine.storage().load_settings() {
        Ok(settings) => !settings.daemon_keep_alive_when_active,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable; keeping work alive"
            );
            false
        }
    }
}

async fn next_cron_due_ms_async(engine: &Arc<InProcessEngine>) -> Option<i64> {
    let eng = Arc::clone(engine);
    match tokio::task::spawn_blocking(move || next_cron_due_ms(&eng)).await {
        Ok(due) => due,
        Err(err) => {
            tracing::warn!(error = %err, "cron schedule blocking read failed");
            None
        }
    }
}

async fn is_idle_async(
    engine: &Arc<InProcessEngine>,
    apps: &Arc<AttachedApps>,
    active_scoped: bool,
    tray_active: bool,
) -> bool {
    if !active_scoped || apps.any() || tray_active {
        return false;
    }
    if engine.active_work_count() == 0 {
        return true;
    }
    let eng = Arc::clone(engine);
    let apps_c = Arc::clone(apps);
    match tokio::task::spawn_blocking(move || is_idle(&eng, &apps_c, active_scoped, tray_active))
        .await
    {
        Ok(idle) => idle,
        Err(err) => {
            tracing::warn!(error = %err, "idle check blocking read failed; keeping work alive");
            false
        }
    }
}

async fn run_due_cron_jobs(engine: &Arc<InProcessEngine>, data_dir: &Path, now_ms: i64) {
    let storage = engine.storage();
    let polled = tokio::task::spawn_blocking(move || {
        bistre_core::cron::poll_due_cron_jobs(&storage, now_ms)
    })
    .await;
    let due = match polled {
        Ok(Ok(due)) => due,
        Ok(Err(err)) => {
            tracing::warn!(key = err.key.as_key(), "cron poll failed");
            return;
        }
        Err(err) => {
            tracing::warn!(error = %err, "cron poll blocking task failed");
            return;
        }
    };
    if !due.is_empty() {
        tracing::info!(count = due.len(), "daemon triggered scheduled cron jobs");
        for job in due {
            // `start_scheduled_run` persists `"started"` or `"failed:<key>"` atomically and spawns
            // a completion watcher, so housekeeping never overwrites settled terminal states.
            if let Err(err) = engine.start_scheduled_run(job).await {
                tracing::warn!(key = err.key.as_key(), "scheduled run did not start");
            }
        }
    }
    // Positive-ownership pruning: only touches registered `cron-worktrees/bistre-cron-*` dirs.
    if let Err(err) = bistre_core::cron::prune_completed_cron_worktrees(
        &engine.storage(),
        data_dir,
        bistre_core::cron::MAX_SCHEDULED_WORKTREES,
    )
    .await
    {
        tracing::warn!(key = err.key.as_key(), "cron worktree pruning failed");
    }
}

/// Event-driven housekeeping: fires due cron jobs and exits an idle active-scoped daemon.
/// Sleeps until the next cron deadline (at most [`MAX_SCHEDULE_SLEEP`]) and wakes early on
/// engine events, cron schedule/resume notifications, or an app attaching or leaving.
pub(crate) fn spawn_idle_and_cron_task(
    engine: Arc<InProcessEngine>,
    data_dir: PathBuf,
    shutdown: Arc<watch::Sender<bool>>,
    apps: Arc<AttachedApps>,
    active_scoped: bool,
    tray_active: Arc<AtomicBool>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut events = engine.subscribe_events();
        let tray_changed = engine.tray_config_changed();
        let cron_wake = bistre_core::cron::cron_wake_notify();
        // Defer first cron/worktree sweep briefly past IPC bind so cold boot never contends.
        tokio::time::sleep(Duration::from_millis(500)).await;
        loop {
            let wake_epoch = bistre_core::cron::cron_wake_epoch();
            let now_ms = unix_now_ms();
            run_due_cron_jobs(&engine, &data_dir, now_ms).await;
            let until_cron = next_cron_due_ms_async(&engine)
                .await
                .map_or(MAX_SCHEDULE_SLEEP, |due| {
                    Duration::from_millis(u64::try_from(due.saturating_sub(now_ms)).unwrap_or(0))
                });
            let idle = is_idle_async(
                &engine,
                &apps,
                active_scoped,
                tray_active.load(Ordering::Relaxed),
            )
            .await;
            let deadline = tokio::time::Instant::now() + housekeeping_wait(until_cron, idle);
            let woke = wait_housekeeping_wake(
                deadline,
                &mut events,
                &apps,
                &tray_changed,
                &cron_wake,
                wake_epoch,
            )
            .await;
            match woke {
                Wake::Closed => break,
                Wake::Deadline => {
                    if idle
                        && is_idle_async(
                            &engine,
                            &apps,
                            active_scoped,
                            tray_active.load(Ordering::Relaxed),
                        )
                        .await
                    {
                        tracing::info!(
                            "active-scoped daemon idle after window close; shutting down cleanly"
                        );
                        if shutdown.send(true).is_err() {
                            tracing::debug!("shutdown receiver already dropped");
                        }
                        break;
                    }
                }
                Wake::Event if engine.update_handed_over() && !apps.any() => {
                    tracing::info!("update handed over and the app left; shutting down");
                    if shutdown.send(true).is_err() {
                        tracing::debug!("shutdown receiver already dropped");
                    }
                    break;
                }
                Wake::Event => {}
            }
        }
    })
}

async fn wait_housekeeping_wake(
    deadline: tokio::time::Instant,
    events: &mut tokio::sync::broadcast::Receiver<EngineEvent>,
    apps: &AttachedApps,
    tray_changed: &Notify,
    cron_wake: &Notify,
    wake_epoch: u64,
) -> Wake {
    let cron_notified = cron_wake.notified();
    tokio::pin!(cron_notified);
    cron_notified.as_mut().enable();
    if bistre_core::cron::cron_wake_epoch() != wake_epoch {
        return Wake::Event;
    }
    loop {
        tokio::select! {
            () = tokio::time::sleep_until(deadline) => return Wake::Deadline,
            recv = events.recv() => match recv {
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return Wake::Closed,
                Ok(ev) if !wakes_housekeeping(&ev) => {}
                _ => return Wake::Event,
            },
            () = apps.changed().notified() => return Wake::Event,
            () = tray_changed.notified() => return Wake::Event,
            () = &mut cron_notified => return Wake::Event,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use bistre_protocol::{CronJobRecord, SystemPowerEvent, ThreadMode, UnattendedPolicy};

    #[test]
    fn housekeeping_waits_within_its_bounds() {
        let hr = Duration::from_secs(3600);
        assert_eq!(housekeeping_wait(Duration::ZERO, false), MIN_SCHEDULE_SLEEP);
        assert_eq!(housekeeping_wait(hr, false), MAX_SCHEDULE_SLEEP);
        assert_eq!(
            housekeeping_wait(hr, true),
            MAX_SCHEDULE_SLEEP.min(IDLE_EXIT_GRACE)
        );
    }

    #[test]
    fn keep_alive_off_lets_a_closed_window_end_live_work() -> Result<(), Box<dyn std::error::Error>>
    {
        let dir = tempfile::tempdir()?;
        let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
        let storage = engine.storage();
        storage.upsert_cron_job(CronJobRecord {
            id: String::new(),
            name: "Nightly".to_owned(),
            workspace_id: "default".to_owned(),
            assistant_id: "default_assistant".to_owned(),
            schedule_expr: "0 3 * * *".to_owned(),
            prompt: "x".to_owned(),
            mode: ThreadMode::Act,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            use_worktree: false,
            enabled: true,
            next_run_ms: unix_now_ms() + 3_600_000,
            last_run_id: None,
            last_status: "idle".to_owned(),
        })?;
        let apps = AttachedApps::default();
        assert!(!is_idle(&engine, &apps, true, false));
        let mut settings = storage.load_settings()?;
        settings.daemon_keep_alive_when_active = false;
        storage.save_settings(settings)?;
        assert!(is_idle(&engine, &apps, true, false));
        assert!(!is_idle(&engine, &apps, true, true));
        assert!(!is_idle(&engine, &apps, false, false));
        Ok(())
    }

    #[test]
    fn only_run_state_events_wake_the_housekeeping() {
        assert!(!wakes_housekeeping(&EngineEvent::DeltaBatch {
            thread_id: "t".to_owned(),
            chunks: Vec::new(),
        }));
        assert!(wakes_housekeeping(&EngineEvent::RunFinished {
            thread_id: "t".to_owned(),
            node_id: "n".to_owned(),
            cancelled: false,
        }));
    }

    #[tokio::test]
    async fn power_reconcile_does_not_loop_back_into_coordinator()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let engine = InProcessEngine::open(dir.path(), Some(bistre_core::VaultKey::generate()?))?;
        let mut rx = engine.power_coordinator().subscribe();
        engine
            .power_coordinator()
            .notify_system_event(SystemPowerEvent::DidResume);
        let first = rx.try_recv()?;
        assert_eq!(first, SystemPowerEvent::DidResume);
        engine.reconcile_power_event(first)?;
        assert!(rx.try_recv().is_err());
        Ok(())
    }
}
