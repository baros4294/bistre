//! Event-driven daemon housekeeping: fires due cron jobs, prunes completed cron-owned worktrees,
//! and handles idle shutdown without blocking the 2-worker Tokio runtime on SQLite I/O.

use std::path::{Path, PathBuf};
use std::sync::Arc;
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_daemon::daemon_serve::AttachedApps;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, EngineEvent};
use tokio::sync::{Notify, watch};

pub(crate) fn resolve_default_data_dir_with(
    is_windows: bool,
    env_lookup: impl Fn(&str) -> Option<std::ffi::OsString>,
) -> BistreResult<PathBuf> {
    let get = |key: &str| match env_lookup(key)?.to_str().map(str::trim) {
        Some("") => None,
        Some(s) => Some(PathBuf::from(s)),
        None => env_lookup(key).filter(|v| !v.is_empty()).map(PathBuf::from),
    };
    let join = |k, a: &str, b: &str| get(k).map(|p| p.join(a).join(b));
    let dir = get("BISTRE_DATA_DIR").or_else(|| {
        if is_windows {
            join("LOCALAPPDATA", "", "Bistre")
                .or_else(|| join("USERPROFILE", r"AppData\Local", "Bistre"))
        } else {
            join("XDG_DATA_HOME", "", "dev.bistre.bistre_app/bistre_data")
                .or_else(|| join("HOME", ".local/share", "dev.bistre.bistre_app/bistre_data"))
        }
    });
    let err = BistreError::with_detail(DiagnosticKey::InvalidInput, "daemon_data_dir_unresolved");
    dir.ok_or(err)
}

pub(crate) fn default_data_dir() -> BistreResult<PathBuf> {
    resolve_default_data_dir_with(cfg!(windows), |key| std::env::var_os(key))
}

/// Longest the daemon sleeps before re-reading cron schedules (the app process may edit them).
pub(crate) const MAX_SCHEDULE_SLEEP: Duration = Duration::from_mins(5);
/// How long an active-scoped daemon waits, with the window closed and no work, before exiting.
pub(crate) const IDLE_EXIT_GRACE: Duration = Duration::from_secs(10);
/// Shortest housekeeping sleep: a due job that could not be advanced never makes the loop spin.
pub(crate) const MIN_SCHEDULE_SLEEP: Duration = Duration::from_secs(1);
/// Settling window after lifecycle events while an app stays attached so post-run RPC bursts
/// finish before trailing SQLite/allocator quiescence reclaim runs.
pub(crate) const POST_ACTIVITY_RECLAIM_DELAY: Duration = Duration::from_secs(3);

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

/// Actions whose deadlines have expired at a given instant, evaluated in strict priority order:
/// cron polling first, quiescence memory reclaim second, idle shutdown last.
#[cfg(test)]
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct DueActions {
    pub(crate) poll_cron: bool,
    pub(crate) reclaim_memory: bool,
    pub(crate) check_idle_shutdown: bool,
}

/// Pure deadline state machine for daemon housekeeping.
///
/// Tracks cron polling, post-activity memory reclaim, and idle shutdown as three independent
/// deadlines so timer wakes never cross-talk or truncate `IDLE_EXIT_GRACE`.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) struct HousekeepingScheduler {
    pub(crate) cron_poll_at: tokio::time::Instant,
    pub(crate) reclaim_at: Option<tokio::time::Instant>,
    pub(crate) idle_shutdown_at: Option<tokio::time::Instant>,
    reclaim_dirty: bool,
    last_reclaimed_activity_ms: Option<i64>,
    idle_exit_grace: Duration,
    post_activity_reclaim_delay: Duration,
}

impl HousekeepingScheduler {
    pub(crate) const fn new(now: tokio::time::Instant) -> Self {
        Self::with_delays(now, IDLE_EXIT_GRACE, POST_ACTIVITY_RECLAIM_DELAY)
    }

    pub(crate) const fn with_delays(
        now: tokio::time::Instant,
        idle_exit_grace: Duration,
        post_activity_reclaim_delay: Duration,
    ) -> Self {
        Self {
            cron_poll_at: now,
            reclaim_at: Some(now),
            idle_shutdown_at: None,
            reclaim_dirty: true,
            last_reclaimed_activity_ms: None,
            idle_exit_grace,
            post_activity_reclaim_delay,
        }
    }

    /// Earliest armed deadline across cron polling, post-activity reclaim, and idle shutdown.
    pub(crate) fn next_deadline(&self) -> tokio::time::Instant {
        let mut next = self.cron_poll_at;
        if let Some(reclaim_at) = self.reclaim_at {
            next = next.min(reclaim_at);
        }
        if let Some(idle_shutdown_at) = self.idle_shutdown_at {
            next = next.min(idle_shutdown_at);
        }
        next
    }

    #[cfg(test)]
    pub(crate) fn due_actions(&self, now: tokio::time::Instant) -> DueActions {
        DueActions {
            poll_cron: self.is_cron_poll_due(now),
            reclaim_memory: self.is_reclaim_due(now),
            check_idle_shutdown: self.is_idle_shutdown_due(now),
        }
    }

    pub(crate) fn is_cron_poll_due(&self, now: tokio::time::Instant) -> bool {
        now >= self.cron_poll_at
    }

    pub(crate) fn is_reclaim_due(&self, now: tokio::time::Instant) -> bool {
        self.reclaim_dirty && self.reclaim_at.is_some_and(|at| now >= at)
    }

    pub(crate) fn is_idle_shutdown_due(&self, now: tokio::time::Instant) -> bool {
        self.idle_shutdown_at.is_some_and(|at| now >= at)
    }

    pub(crate) fn record_cron_poll(
        &mut self,
        now: tokio::time::Instant,
        now_ms: i64,
        next_due_ms: Option<i64>,
    ) {
        let wait = next_due_ms
            .map_or(MAX_SCHEDULE_SLEEP, |due| {
                Duration::from_millis(u64::try_from(due.saturating_sub(now_ms)).unwrap_or(0))
            })
            .clamp(MIN_SCHEDULE_SLEEP, MAX_SCHEDULE_SLEEP);
        self.cron_poll_at = now + wait;
        self.reclaim_dirty = true;
        self.reclaim_at.get_or_insert(now);
    }

    pub(crate) const fn on_cron_schedule(&mut self, now: tokio::time::Instant) {
        self.cron_poll_at = now;
    }

    pub(crate) fn on_lifecycle(&mut self, now: tokio::time::Instant) {
        self.reclaim_dirty = true;
        self.reclaim_at = Some(now + self.post_activity_reclaim_delay);
    }

    pub(crate) fn observe_activity(&mut self, now: tokio::time::Instant, activity_ms: i64) {
        if self.last_reclaimed_activity_ms != Some(activity_ms) {
            self.reclaim_dirty = true;
            if self.reclaim_at.is_none() {
                self.reclaim_at = Some(now + self.post_activity_reclaim_delay);
            }
        }
    }

    pub(crate) const fn record_reclaim(&mut self, activity_ms: i64) {
        self.reclaim_at = None;
        self.reclaim_dirty = false;
        self.last_reclaimed_activity_ms = Some(activity_ms);
    }

    pub(crate) const fn defer_reclaim_while_active(&mut self) {
        self.reclaim_at = None;
    }

    pub(crate) fn sync_idle(&mut self, now: tokio::time::Instant, idle: bool) {
        if idle {
            self.idle_shutdown_at
                .get_or_insert_with(|| now + self.idle_exit_grace);
        } else {
            self.idle_shutdown_at = None;
        }
    }
}

/// Events that change whether work is running (and so the idle exit); deltas do not.
pub(crate) const fn wakes_housekeeping(event: &EngineEvent) -> bool {
    matches!(
        event,
        EngineEvent::RunStarted { .. }
            | EngineEvent::RunFinished { .. }
            | EngineEvent::RunStateChanged { .. }
            | EngineEvent::BackgroundTaskUpdated { .. }
    )
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
struct HousekeepingState {
    has_active_work: bool,
    idle: bool,
}

fn evaluate_housekeeping_state(
    engine: &InProcessEngine,
    apps: &AttachedApps,
    active_scoped: bool,
    tray_active: bool,
    need_work_when_not_idle: bool,
) -> HousekeepingState {
    let can_be_idle = active_scoped && !apps.any() && !tray_active;
    if !can_be_idle && !need_work_when_not_idle {
        return HousekeepingState {
            has_active_work: false,
            idle: false,
        };
    }
    let has_active_work = engine.active_work_summary().is_active();
    if !can_be_idle {
        return HousekeepingState {
            has_active_work,
            idle: false,
        };
    }
    if !has_active_work {
        return HousekeepingState {
            has_active_work: false,
            idle: true,
        };
    }
    let idle = match engine.storage().load_settings() {
        Ok(settings) => !settings.daemon_keep_alive_when_active,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "settings unreadable; keeping work alive"
            );
            false
        }
    };
    HousekeepingState {
        has_active_work,
        idle,
    }
}

/// Whether an active-scoped daemon has nothing to stay for: no app is attached, no Linux tray icon
/// is active, and either no work is live or the user turned off "keep running while a run is
/// active". Unreadable settings keep it running (the default), so a broken file never ends a run.
#[cfg(test)]
pub(crate) fn is_idle(
    engine: &InProcessEngine,
    apps: &AttachedApps,
    active_scoped: bool,
    tray_active: bool,
) -> bool {
    evaluate_housekeeping_state(engine, apps, active_scoped, tray_active, false).idle
}

async fn run_due_cron_jobs(
    engine: &Arc<InProcessEngine>,
    data_dir: &Path,
    now_ms: i64,
) -> Option<i64> {
    let storage = engine.storage();
    let polled = bistre_core::task_spawn::spawn_blocking_erased(move || {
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
        for claimed in outcome.due_jobs {
            // `start_claimed_run` transfers the poll's `CronClaimGuard` into the shared launch
            // and settlement path so failed starts or dropped futures always release the claim.
            if let Err(err) = engine.start_claimed_run(claimed).await {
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
    tray_active: watch::Receiver<bool>,
    events: bistre_core::EngineEventReceiver,
    cron_wake: Arc<Notify>,
    cron_epoch: fn() -> u64,
    initial_delay: Duration,
    #[cfg(test)]
    idle_wait_override: Option<Duration>,
    #[cfg(test)]
    post_activity_reclaim_override: Option<Duration>,
    #[cfg(test)]
    reclaim_count: Option<Arc<std::sync::atomic::AtomicUsize>>,
}

impl HousekeepingLoop {
    async fn evaluate_state_async(&mut self, check_work_when_not_idle: bool) -> HousekeepingState {
        let tray = *self.tray_active.borrow_and_update();
        let can_be_idle = self.active_scoped && !self.apps.any() && !tray;
        if !can_be_idle && !check_work_when_not_idle {
            return HousekeepingState {
                has_active_work: false,
                idle: false,
            };
        }
        let (eng, apps, scoped) = (
            Arc::clone(&self.engine),
            Arc::clone(&self.apps),
            self.active_scoped,
        );
        match bistre_core::task_spawn::spawn_blocking_erased(move || {
            evaluate_housekeeping_state(&eng, &apps, scoped, tray, check_work_when_not_idle)
        })
        .await
        {
            Ok(state) => state,
            Err(err) => {
                tracing::warn!(
                    error = %err,
                    "housekeeping state blocking read failed; keeping work alive"
                );
                HousekeepingState {
                    has_active_work: true,
                    idle: false,
                }
            }
        }
    }

    async fn is_idle_async(&mut self) -> bool {
        self.evaluate_state_async(false).await.idle
    }

    async fn run_reclaim(&self) {
        reclaim_quiescent_memory(self.engine.as_ref()).await;
        #[cfg(test)]
        if let Some(counter) = &self.reclaim_count {
            counter.fetch_add(1, std::sync::atomic::Ordering::SeqCst);
        }
    }

    fn emit_shutdown(&self) {
        if self.shutdown.send(true).is_err() {
            tracing::debug!("shutdown receiver already dropped");
        }
    }
}

async fn reclaim_quiescent_memory(engine: &InProcessEngine) {
    if let Err(err) = bistre_core::EngineClient::reclaim_idle_memory(engine).await {
        tracing::debug!(
            key = err.key.as_key(),
            "daemon quiescence memory reclaim skipped"
        );
        bistre_crypto::purge_os_allocator();
    }
}

async fn run_housekeeping_loop(mut ctx: HousekeepingLoop) {
    let tray_changed = ctx.engine.tray_config_changed();
    if !ctx.initial_delay.is_zero() {
        // Defer first cron/worktree sweep briefly past IPC bind so cold boot never contends.
        tokio::time::sleep(ctx.initial_delay).await;
    }
    let mut wake_epoch = (ctx.cron_epoch)();
    #[cfg(test)]
    let mut scheduler = HousekeepingScheduler::with_delays(
        tokio::time::Instant::now(),
        ctx.idle_wait_override.unwrap_or(IDLE_EXIT_GRACE),
        ctx.post_activity_reclaim_override
            .unwrap_or(POST_ACTIVITY_RECLAIM_DELAY),
    );
    #[cfg(not(test))]
    let mut scheduler = HousekeepingScheduler::new(tokio::time::Instant::now());
    loop {
        if scheduler.is_cron_poll_due(tokio::time::Instant::now()) {
            wake_epoch = (ctx.cron_epoch)();
            let next_due_ms = run_due_cron_jobs(&ctx.engine, &ctx.data_dir, unix_now_ms()).await;
            scheduler.record_cron_poll(tokio::time::Instant::now(), unix_now_ms(), next_due_ms);
        }

        let now = tokio::time::Instant::now();
        let activity_ms = ctx.apps.last_activity_ms();
        scheduler.observe_activity(now, activity_ms);
        let reclaim_due = scheduler.is_reclaim_due(now);
        let state = ctx.evaluate_state_async(reclaim_due).await;
        if reclaim_due {
            if state.has_active_work {
                scheduler.defer_reclaim_while_active();
            } else {
                ctx.run_reclaim().await;
                scheduler.record_reclaim(activity_ms);
            }
        }

        let now = tokio::time::Instant::now();
        scheduler.sync_idle(now, state.idle);
        if scheduler.is_idle_shutdown_due(now) {
            if ctx.is_idle_async().await {
                tracing::info!(
                    "active-scoped daemon idle after window close; shutting down cleanly"
                );
                ctx.emit_shutdown();
                break;
            }
            scheduler.sync_idle(tokio::time::Instant::now(), false);
        }

        let deadline = scheduler.next_deadline();
        match wait_housekeeping_wake(deadline, &mut ctx, &tray_changed, wake_epoch).await {
            Wake::Closed => break,
            Wake::Deadline => {}
            Wake::CronSchedule => scheduler.on_cron_schedule(tokio::time::Instant::now()),
            Wake::Lifecycle if ctx.engine.update_handed_over() && !ctx.apps.any() => {
                tracing::info!("update handed over and the app left; shutting down");
                ctx.emit_shutdown();
                break;
            }
            Wake::Lifecycle => scheduler.on_lifecycle(tokio::time::Instant::now()),
        }
    }
}

/// Event-driven housekeeping: fires due cron jobs and exits an idle active-scoped daemon.
/// Sleeps until the next cron deadline (at most [`MAX_SCHEDULE_SLEEP`]) and wakes early on
/// engine events, cron schedule/resume notifications, or an app attaching or leaving.
pub(crate) fn spawn_housekeeping_task(
    engine: Arc<InProcessEngine>,
    data_dir: PathBuf,
    shutdown: Arc<watch::Sender<bool>>,
    apps: Arc<AttachedApps>,
    active_scoped: bool,
    tray_active: watch::Receiver<bool>,
) -> tokio::task::JoinHandle<()> {
    let events = engine.subscribe_events();
    bistre_core::task_spawn::spawn_erased(run_housekeeping_loop(HousekeepingLoop {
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
        #[cfg(test)]
        idle_wait_override: None,
        #[cfg(test)]
        post_activity_reclaim_override: None,
        #[cfg(test)]
        reclaim_count: None,
    }))
}

async fn wait_tray_active_change(rx: &mut watch::Receiver<bool>) {
    if rx.changed().await.is_err() {
        std::future::pending::<()>().await;
    }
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
            () = wait_tray_active_change(&mut ctx.tray_active) => return Wake::Lifecycle,
            () = &mut cron_notified => return Wake::CronSchedule,
        }
    }
}

#[cfg(test)]
#[path = "housekeeping_tests.rs"]
mod tests;
