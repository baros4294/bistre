//! Event-driven daemon housekeeping: fires due cron jobs and handles idle shutdown
//! without blocking the 2-worker Tokio runtime on SQLite I/O.

use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_core::InProcessEngine;
use bistre_core::daemon_serve::AttachedApps;
use bistre_protocol::EngineEvent;
use tokio::sync::Notify;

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

async fn run_due_cron_jobs(engine: &Arc<InProcessEngine>, now_ms: i64) {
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
    if due.is_empty() {
        return;
    }
    tracing::info!(count = due.len(), "daemon triggered scheduled cron jobs");
    for job in due {
        let (last_run_id, last_status) = match engine.start_scheduled_run(job.clone()).await {
            Ok(thread_id) => (Some(thread_id), "started".to_owned()),
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "scheduled run did not start");
                (job.last_run_id.clone(), err.key.as_key().to_owned())
            }
        };
        let storage = engine.storage();
        let job_id = job.id;
        let saved = tokio::task::spawn_blocking(move || {
            storage.update_cron_job_run_state(job_id, last_run_id, last_status)
        })
        .await;
        match saved {
            Ok(Ok(())) => {}
            Ok(Err(err)) => {
                tracing::warn!(key = err.key.as_key(), "saving the job's last run failed");
            }
            Err(err) => tracing::warn!(error = %err, "saving the job's last run task panicked"),
        }
    }
}

/// Event-driven housekeeping: fires due cron jobs and exits an idle active-scoped daemon.
/// Sleeps until the next cron deadline (at most [`MAX_SCHEDULE_SLEEP`]) and wakes early on
/// engine events or an app attaching or leaving; it never polls on a short timer.
pub(crate) fn spawn_idle_and_cron_task(
    engine: Arc<InProcessEngine>,
    shutdown: Arc<Notify>,
    apps: Arc<AttachedApps>,
    active_scoped: bool,
    tray_active: Arc<AtomicBool>,
) -> tokio::task::JoinHandle<()> {
    tokio::spawn(async move {
        let mut events = engine.subscribe_events();
        let tray_changed = engine.tray_config_changed();
        loop {
            let now_ms = unix_now_ms();
            run_due_cron_jobs(&engine, now_ms).await;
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
            let woke = wait_housekeeping_wake(deadline, &mut events, &apps, &tray_changed).await;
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
                        shutdown.notify_waiters();
                        break;
                    }
                }
                Wake::Event if engine.update_handed_over() && !apps.any() => {
                    tracing::info!("update handed over and the app left; shutting down");
                    shutdown.notify_waiters();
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
) -> Wake {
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
        }
    }
}
