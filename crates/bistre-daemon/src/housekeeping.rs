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
    CronSchedule,
    Lifecycle,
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

async fn run_due_cron_jobs(
    engine: &Arc<InProcessEngine>,
    data_dir: &Path,
    now_ms: i64,
) -> Option<i64> {
    let storage = engine.storage();
    let polled = tokio::task::spawn_blocking(move || {
        bistre_core::cron::poll_due_cron_jobs_with_next_due(&storage, now_ms)
    })
    .await;
    let outcome = match polled {
        Ok(Ok(outcome)) => outcome,
        Ok(Err(err)) => {
            tracing::warn!(key = err.key.as_key(), "cron poll failed");
            return None;
        }
        Err(err) => {
            tracing::warn!(error = %err, "cron poll blocking task failed");
            return None;
        }
    };
    if !outcome.due_jobs.is_empty() {
        tracing::info!(
            count = outcome.due_jobs.len(),
            "daemon triggered scheduled cron jobs"
        );
        for job in outcome.due_jobs {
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
    outcome.next_due_ms
}

struct HousekeepingLoop {
    engine: Arc<InProcessEngine>,
    data_dir: PathBuf,
    shutdown: Arc<watch::Sender<bool>>,
    apps: Arc<AttachedApps>,
    active_scoped: bool,
    tray_active: Arc<AtomicBool>,
    events: tokio::sync::broadcast::Receiver<EngineEvent>,
    cron_wake: Arc<Notify>,
    cron_epoch: fn() -> u64,
    initial_delay: Duration,
}

impl HousekeepingLoop {
    async fn is_idle_async(&self) -> bool {
        let tray = self.tray_active.load(Ordering::Relaxed);
        if !self.active_scoped || self.apps.any() || tray {
            return false;
        }
        if self.engine.active_work_count() == 0 {
            return true;
        }
        let (eng, apps, scoped) = (
            Arc::clone(&self.engine),
            Arc::clone(&self.apps),
            self.active_scoped,
        );
        match tokio::task::spawn_blocking(move || is_idle(&eng, &apps, scoped, tray)).await {
            Ok(idle) => idle,
            Err(err) => {
                tracing::warn!(error = %err, "idle check blocking read failed; keeping work alive");
                false
            }
        }
    }
}

async fn run_housekeeping_loop(mut ctx: HousekeepingLoop) {
    let tray_changed = ctx.engine.tray_config_changed();
    if !ctx.initial_delay.is_zero() {
        // Defer first cron/worktree sweep briefly past IPC bind so cold boot never contends.
        tokio::time::sleep(ctx.initial_delay).await;
    }
    let mut cached_next_cron_ms: Option<i64> = None;
    let mut needs_cron_poll = true;
    let mut wake_epoch = (ctx.cron_epoch)();
    let mut last_cron_poll = tokio::time::Instant::now();
    loop {
        let now_ms = unix_now_ms();
        if needs_cron_poll {
            wake_epoch = (ctx.cron_epoch)();
            cached_next_cron_ms = run_due_cron_jobs(&ctx.engine, &ctx.data_dir, now_ms).await;
            last_cron_poll = tokio::time::Instant::now();
            needs_cron_poll = false;
        }
        let until_cron = cached_next_cron_ms.map_or(MAX_SCHEDULE_SLEEP, |due| {
            Duration::from_millis(u64::try_from(due.saturating_sub(now_ms)).unwrap_or(0))
        });
        let idle = ctx.is_idle_async().await;
        let deadline = tokio::time::Instant::now() + housekeeping_wait(until_cron, idle);
        match wait_housekeeping_wake(deadline, &mut ctx, &tray_changed, wake_epoch).await {
            Wake::Closed => break,
            Wake::Deadline => {
                if idle && ctx.is_idle_async().await {
                    tracing::info!(
                        "active-scoped daemon idle after window close; shutting down cleanly"
                    );
                    if ctx.shutdown.send(true).is_err() {
                        tracing::debug!("shutdown receiver already dropped");
                    }
                    break;
                }
                needs_cron_poll = cached_next_cron_ms.is_some_and(|due| unix_now_ms() >= due)
                    || last_cron_poll.elapsed() >= MAX_SCHEDULE_SLEEP;
            }
            Wake::CronSchedule => needs_cron_poll = true,
            Wake::Lifecycle if ctx.engine.update_handed_over() && !ctx.apps.any() => {
                tracing::info!("update handed over and the app left; shutting down");
                if ctx.shutdown.send(true).is_err() {
                    tracing::debug!("shutdown receiver already dropped");
                }
                break;
            }
            Wake::Lifecycle => {}
        }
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
    let events = engine.subscribe_events();
    tokio::spawn(run_housekeeping_loop(HousekeepingLoop {
        engine,
        data_dir,
        shutdown,
        apps,
        active_scoped,
        tray_active,
        events,
        cron_wake: bistre_core::cron::cron_wake_notify(),
        cron_epoch: bistre_core::cron::cron_wake_epoch,
        initial_delay: Duration::from_millis(500),
    }))
}

async fn wait_housekeeping_wake(
    deadline: tokio::time::Instant,
    ctx: &mut HousekeepingLoop,
    tray_changed: &Notify,
    wake_epoch: u64,
) -> Wake {
    let cron_notified = ctx.cron_wake.notified();
    tokio::pin!(cron_notified);
    cron_notified.as_mut().enable();
    if (ctx.cron_epoch)() != wake_epoch {
        return Wake::CronSchedule;
    }
    loop {
        tokio::select! {
            () = tokio::time::sleep_until(deadline) => return Wake::Deadline,
            recv = ctx.events.recv() => match recv {
                Err(tokio::sync::broadcast::error::RecvError::Closed) => return Wake::Closed,
                Ok(ev) if !wakes_housekeeping(&ev) => {}
                _ => return Wake::Lifecycle,
            },
            () = ctx.apps.changed().notified() => return Wake::Lifecycle,
            () = tray_changed.notified() => return Wake::Lifecycle,
            () = &mut cron_notified => return Wake::CronSchedule,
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
            failed: false,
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

    async fn flush_housekeeping_event_bus(
        tx: &tokio::sync::broadcast::Sender<EngineEvent>,
    ) -> Result<(), Box<dyn std::error::Error>> {
        tx.send(EngineEvent::DeltaBatch {
            thread_id: "flush".to_owned(),
            chunks: Vec::new(),
        })?;
        for _ in 0..400 {
            if tx.is_empty() {
                return Ok(());
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        Err("housekeeping loop did not drain event bus".into())
    }

    fn seed_due_job_and_excess_worktrees(
        engine: &InProcessEngine,
        data_dir: &Path,
    ) -> Result<(String, PathBuf), Box<dyn std::error::Error>> {
        let storage = engine.storage();
        let job = storage.upsert_cron_job(CronJobRecord {
            id: String::new(),
            name: "Lifecycle Skip".to_owned(),
            workspace_id: "default".to_owned(),
            assistant_id: "default_assistant".to_owned(),
            schedule_expr: "every 5m".to_owned(),
            prompt: "ping".to_owned(),
            mode: ThreadMode::Act,
            unattended_policy: UnattendedPolicy::PauseAndNotify,
            use_worktree: false,
            enabled: true,
            next_run_ms: unix_now_ms() - 60_000,
            last_run_id: None,
            last_status: "idle".to_owned(),
        })?;
        let cron_root = bistre_core::cron::cron_worktrees_root(data_dir);
        std::fs::create_dir_all(&cron_root)?;
        let excess_count = bistre_core::cron::MAX_SCHEDULED_WORKTREES + 1;
        let mut entries = Vec::with_capacity(excess_count);
        for idx in 0..excess_count {
            let wt = cron_root.join(format!("bistre-cron-test-{idx}"));
            std::fs::create_dir_all(&wt)?;
            entries.push(bistre_core::cron::RegisteredCronWorktree {
                path: wt.display().to_string(),
                source_root: data_dir.display().to_string(),
                job_id: job.id.clone(),
                thread_id: format!("t-done-{idx}"),
                used_git_worktree: false,
                created_at_ms: 1_000 + i64::try_from(idx).unwrap_or(0),
            });
        }
        bistre_core::cron::save_registered_cron_worktrees(&storage, &entries)?;
        let oldest_wt = PathBuf::from(&entries.first().ok_or("missing seeded worktree")?.path);
        Ok((job.id, oldest_wt))
    }

    #[tokio::test]
    async fn lifecycle_wakes_skip_cron_polling_and_worktree_pruning()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let engine = Arc::new(InProcessEngine::open(
            dir.path(),
            Some(bistre_core::VaultKey::generate()?),
        )?);
        let apps = Arc::new(AttachedApps::default());
        let (shutdown_tx, _shutdown_rx) = watch::channel(false);
        let shutdown = Arc::new(shutdown_tx);
        let tray_active = Arc::new(AtomicBool::new(false));
        let cron_wake = Arc::new(Notify::new());
        let (tx, rx) = tokio::sync::broadcast::channel::<EngineEvent>(16);

        let handle = tokio::spawn(run_housekeeping_loop(HousekeepingLoop {
            engine: Arc::clone(&engine),
            data_dir: dir.path().to_path_buf(),
            shutdown: Arc::clone(&shutdown),
            apps: Arc::clone(&apps),
            active_scoped: true,
            tray_active: Arc::clone(&tray_active),
            events: rx,
            cron_wake: Arc::clone(&cron_wake),
            cron_epoch: || 0,
            initial_delay: Duration::ZERO,
        }));
        flush_housekeeping_event_bus(&tx).await?;

        // Seed a due cron job and excess completed worktrees directly in storage without
        // notifying the cron scheduler, so only a cron poll would claim or prune them.
        let storage = engine.storage();
        let (job_id, oldest_wt) = seed_due_job_and_excess_worktrees(&engine, dir.path())?;

        // Trigger Wake::Lifecycle via both apps.changed() and EngineEvent::RunFinished.
        apps.touch_activity();
        tx.send(EngineEvent::RunFinished {
            thread_id: "t-live".to_owned(),
            node_id: "n-live".to_owned(),
            cancelled: false,
            failed: false,
        })?;
        flush_housekeeping_event_bus(&tx).await?;

        let after_lifecycle = storage
            .list_cron_jobs()?
            .into_iter()
            .find(|j| j.id == job_id)
            .ok_or("seeded cron job missing")?;
        assert_eq!(after_lifecycle.last_status, "idle");
        assert!(
            std::fs::symlink_metadata(&oldest_wt).is_ok(),
            "Wake::Lifecycle must not prune cron worktrees"
        );

        // Now send Wake::CronSchedule and confirm both polling and pruning run.
        cron_wake.notify_one();
        let mut cron_ran = false;
        for _ in 0..400 {
            let current = storage
                .list_cron_jobs()?
                .into_iter()
                .find(|j| j.id == job_id)
                .ok_or("seeded cron job missing after cron wake")?;
            if current.last_status != "idle" && std::fs::symlink_metadata(&oldest_wt).is_err() {
                cron_ran = true;
                break;
            }
            tokio::time::sleep(Duration::from_millis(5)).await;
        }
        assert!(
            cron_ran,
            "Wake::CronSchedule must poll due cron jobs and prune excess completed worktrees"
        );

        drop(tx);
        handle.await?;
        Ok(())
    }
}
