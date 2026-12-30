//! Event-driven background shell task control plane.
//!
//! Commands that exceed `wait_ms` (or explicitly pass `background: true`) transition into a
//! contained OS process tracked here and persisted in SQLite `background_tasks`. While running,
//! the agent can end its turn immediately (zero polling, 0.0% idle CPU); the OS child-exit
//! future pushes a bounded wakeup payload and wakes the thread's run loop reactively.

#[cfg(feature = "desktop-host")]
mod launch;
#[cfg(feature = "desktop-host")]
mod launch_guard;
pub(crate) mod lifecycle;
mod state;
#[cfg(feature = "desktop-host")]
mod supervisor;

use std::{
    collections::VecDeque,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};

use bistre_protocol::{BackgroundTaskRecord, BistreResult, lock_or_recover};
use bistre_storage::StorageHandle;
use tokio::sync::{Notify, broadcast, oneshot};

use self::lifecycle::CancelReason;
pub(crate) use self::lifecycle::CompletedWakeup;
#[cfg(any(test, feature = "desktop-host"))]
pub(crate) use self::lifecycle::WakeupKind;
#[cfg(feature = "desktop-host")]
use self::state::LiveTaskEntry;
use self::state::{
    MAX_STDIN_BYTES, MAX_TASK_OUTPUT_TAIL_BYTES, ManagerState, send_kills, stdin_too_large_err,
    task_not_running_err, thread_mismatch_err,
};
use crate::{
    agent::bg_task_io::{read_confined_task_log, tail_utf8},
    events::{note_write, warn_err},
    providers::AtomicStopSignal,
    task_spawn::drain_join_set,
    tools::ToolExecutionOutput,
    turn_context::utc_now_unix_ms,
};

/// Maximum concurrent running background tasks per chat thread.
#[cfg(feature = "desktop-host")]
pub(crate) const MAX_ACTIVE_TASKS_PER_THREAD: usize = 8;
/// Default synchronous wait before auto-backgrounding a shell command (ms).
pub(crate) const DEFAULT_SHELL_WAIT_MS: u64 = 60_000;
/// Maximum allowed `wait_ms` before auto-backgrounding (ms).
#[cfg(feature = "desktop-host")]
pub(crate) const MAX_SHELL_WAIT_MS: u64 = 120_000;
/// Maximum reactive auto-wakeups allowed per user prompt before yielding back to the user.
pub(crate) const MAX_REACTIVE_WAKEUPS: u32 = 16;
/// Bounded stdin message queue depth per running task.
#[cfg(feature = "desktop-host")]
pub(super) const STDIN_QUEUE_CAP: usize = 16;

/// Process-wide coordinator for contained background shell commands.
pub struct BackgroundTaskManager {
    pub(super) data_dir: PathBuf,
    pub(super) storage: Arc<StorageHandle>,
    #[cfg(feature = "desktop-host")]
    pub(super) events_tx: broadcast::Sender<crate::BroadcastEvent>,
    state: Arc<Mutex<ManagerState>>,
    pub(super) supervisors: Mutex<crate::task_spawn::ErasedJoinSet<()>>,
}

impl std::fmt::Debug for BackgroundTaskManager {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("BackgroundTaskManager")
            .field("data_dir", &self.data_dir)
            .finish_non_exhaustive()
    }
}

impl Drop for BackgroundTaskManager {
    fn drop(&mut self) {
        self.kill_all();
    }
}

impl BackgroundTaskManager {
    pub fn new(
        data_dir: PathBuf,
        storage: Arc<StorageHandle>,
        events_tx: broadcast::Sender<crate::BroadcastEvent>,
    ) -> Self {
        let now_ms = utc_now_unix_ms();
        note_write(
            "reconcile_bg_tasks",
            storage.reconcile_stale_background_tasks(now_ms),
        );
        #[cfg(not(feature = "desktop-host"))]
        drop(events_tx);
        Self {
            data_dir,
            storage,
            #[cfg(feature = "desktop-host")]
            events_tx,
            state: Arc::new(Mutex::new(ManagerState::default())),
            supervisors: Mutex::new(crate::task_spawn::ErasedJoinSet::new()),
        }
    }

    /// Returns the thread-scoped wakeup notifier (created lazily).
    pub(crate) fn wakeup_notifier(&self, thread_id: &str) -> Arc<Notify> {
        lock_or_recover(&self.state, "bg_tasks_notifier").ensure_notifier(thread_id)
    }

    /// Counts non-terminal live background tasks plus queued reactive wakeups awaiting delivery.
    pub fn live_task_count(&self) -> u32 {
        let guard = lock_or_recover(&self.state, "bg_tasks_live_count");
        let live_tasks = guard
            .tasks
            .values()
            .filter(|t| !t.lifecycle.is_terminal())
            .count();
        let pending_wakeups: usize = guard.wakeups.values().map(VecDeque::len).sum();
        u32::try_from(live_tasks.saturating_add(pending_wakeups)).unwrap_or(u32::MAX)
    }

    /// Whether `thread_id` has any running non-daemon shell tasks.
    pub(crate) fn has_active_non_daemon_tasks(&self, thread_id: &str) -> bool {
        let g = lock_or_recover(&self.state, "bg_tasks_active");
        g.tasks
            .values()
            .any(|t| t.thread_id == thread_id && !t.is_daemon && !t.lifecycle.is_terminal())
    }

    /// Whether `thread_id` has any live or persisted background tasks (used to gate `task_control`).
    pub(crate) fn has_any_tasks(&self, thread_id: &str) -> bool {
        let live = lock_or_recover(&self.state, "bg_tasks_any")
            .tasks
            .values()
            .any(|t| t.thread_id == thread_id);
        if live {
            return true;
        }
        match self.storage.list_background_tasks(Some(thread_id), 1) {
            Ok(rows) => !rows.is_empty(),
            Err(err) => {
                warn_err(&err, "checking persisted background tasks failed");
                false
            }
        }
    }

    /// Drains all completed background wakeups queued for `thread_id`.
    pub(crate) fn drain_wakeups(&self, thread_id: &str) -> Vec<CompletedWakeup> {
        let mut guard = lock_or_recover(&self.state, "bg_tasks_drain");
        guard.wakeups.remove(thread_id).map_or_default(Vec::from)
    }

    /// Spawns a contained shell command. If `!force_background` and the command exits within
    /// `wait_ms`, returns the complete result synchronously; otherwise promotes it to a persisted
    /// background task that wakes the run reactively upon exit.
    #[cfg(feature = "desktop-host")]
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit immutable run context, command, wait policy, and cancel signal."
    )]
    pub async fn run_or_background_shell(
        &self,
        root_path: &Path,
        thread_id: &str,
        run_id: &str,
        command: &str,
        label: Option<&str>,
        wait_ms: u64,
        force_background: bool,
        is_daemon: bool,
        cancel_flag: &Arc<AtomicStopSignal>,
    ) -> BistreResult<ToolExecutionOutput> {
        launch::run_or_background_shell_impl(
            self,
            root_path,
            thread_id,
            run_id,
            command,
            label,
            wait_ms,
            force_background,
            is_daemon,
            cancel_flag,
        )
        .await
    }

    #[cfg(not(feature = "desktop-host"))]
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit immutable run context, command, wait policy, and cancel signal."
    )]
    pub async fn run_or_background_shell(
        &self,
        _root_path: &Path,
        _thread_id: &str,
        _run_id: &str,
        _command: &str,
        _label: Option<&str>,
        _wait_ms: u64,
        _force_background: bool,
        _is_daemon: bool,
        _cancel_flag: &Arc<AtomicStopSignal>,
    ) -> BistreResult<ToolExecutionOutput> {
        std::future::ready(Err(crate::tool_spill::err_invalid("desktop_host_required"))).await
    }

    /// Sends bounded UTF-8 input only when `task_id` is owned by `thread_id` (fail closed on
    /// ownership mismatch, terminal task, or oversized payload).
    pub async fn send_input_for_thread(
        &self,
        thread_id: &str,
        task_id: &str,
        input: &str,
    ) -> BistreResult<()> {
        if input.len() > MAX_STDIN_BYTES {
            return Err(stdin_too_large_err());
        }
        let tx = {
            let guard = lock_or_recover(&self.state, "bg_task_stdin_owned");
            let entry = guard.tasks.get(task_id).ok_or_else(task_not_running_err)?;
            if entry.thread_id != thread_id {
                return Err(thread_mismatch_err());
            }
            if entry.lifecycle.is_terminal() {
                return Err(task_not_running_err());
            }
            entry.stdin_tx.clone()
        }
        .ok_or_else(task_not_running_err)?;
        tx.send(input.as_bytes().to_vec())
            .await
            .map_err(|_| crate::tool_spill::err_internal("task_stdin_closed"))
    }

    fn kill_task_unscoped(&self, task_id: &str, reason: CancelReason) -> bool {
        let kill_tx = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill");
            let Some(entry) = guard.tasks.get_mut(task_id) else {
                return false;
            };
            entry.lifecycle.request_cancel(reason);
            entry.stdin_tx.take();
            entry.kill_tx.take()
        };
        kill_tx.is_some_and(|tx| tx.send(()).is_ok())
    }

    #[cfg(feature = "desktop-host")]
    pub(super) fn kill_task_with_reason(&self, task_id: &str, reason: CancelReason) -> bool {
        self.kill_task_unscoped(task_id, reason)
    }

    /// Terminates one running background task and its entire process tree.
    pub(crate) fn kill_task(&self, task_id: &str) -> bool {
        self.kill_task_unscoped(task_id, CancelReason::UserKill)
    }

    /// Terminates a running task only when owned by `thread_id`.
    pub fn kill_task_for_thread(&self, thread_id: &str, task_id: &str) -> BistreResult<bool> {
        let kill_tx = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill");
            let Some(entry) = guard.tasks.get_mut(task_id) else {
                return Ok(false);
            };
            if entry.thread_id != thread_id {
                return Err(thread_mismatch_err());
            }
            entry.lifecycle.request_cancel(CancelReason::UserKill);
            entry.stdin_tx.take();
            entry.kill_tx.take()
        };
        Ok(kill_tx.is_some_and(|tx| tx.send(()).is_ok()))
    }

    fn kill_matching(&self, thread_id: Option<&str>, reason: CancelReason, log_msg: &str) {
        let killers: Vec<oneshot::Sender<()>> = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill_batch");
            if let Some(tid) = thread_id {
                guard.advance_thread_epoch(tid);
                guard.wakeups.remove(tid);
                guard.notifiers.remove(tid);
            } else {
                guard.advance_all_thread_epochs();
                guard.wakeups.clear();
                guard.notifiers.clear();
            }
            guard
                .tasks
                .values_mut()
                .filter(|e| thread_id.is_none_or(|tid| e.thread_id == tid))
                .filter_map(|e| {
                    e.lifecycle.request_cancel(reason);
                    e.stdin_tx.take();
                    e.kill_tx.take()
                })
                .collect()
        };
        send_kills(killers, log_msg);
    }

    /// Terminates all background tasks owned by `thread_id` (used on Stop / delete chat).
    pub(crate) fn kill_thread_tasks(&self, thread_id: &str) {
        self.kill_matching(
            Some(thread_id),
            CancelReason::ThreadStop,
            "background task already exited before thread kill",
        );
    }

    /// Terminates every running background task during engine shutdown.
    pub fn kill_all(&self) {
        self.kill_matching(
            None,
            CancelReason::Shutdown,
            "background task already exited before shutdown",
        );
    }

    /// Signals all running background tasks to stop and awaits supervisor completion up to
    /// `timeout`, aborting stragglers on expiry. Returns `true` when every supervisor finished
    /// before the deadline.
    pub async fn terminate_all_tasks(&self, timeout: Duration) -> bool {
        self.kill_all();
        let mut supervisors = std::mem::take(&mut *lock_or_recover(
            &self.supervisors,
            "bg_task_supervisors",
        ));
        drain_join_set(&mut supervisors, timeout, "background task supervisors").await
    }

    /// Lists persisted background tasks (with live in-memory output tails merged in).
    pub(crate) fn list_tasks(
        &self,
        thread_id: Option<&str>,
        limit: usize,
    ) -> BistreResult<Vec<BackgroundTaskRecord>> {
        let mut records = self.storage.list_background_tasks(thread_id, limit)?;
        let guard = lock_or_recover(&self.state, "bg_task_list");
        for rec in &mut records {
            if let Some(live) = guard.tasks.get(&rec.id) {
                let snap = lock_or_recover(&live.snapshot, "bg_task_list_snap");
                rec.output_tail.clone_from(&snap.output_tail);
                rec.status = snap.status;
            }
            if rec.output_tail.len() > MAX_TASK_OUTPUT_TAIL_BYTES {
                rec.output_tail = tail_utf8(&rec.output_tail, MAX_TASK_OUTPUT_TAIL_BYTES);
            }
        }
        Ok(records)
    }

    /// Reads one task's latest metadata and bounded captured output tail (confined strictly to `task_logs`).
    pub(crate) fn read_task_output(
        &self,
        task_id: &str,
    ) -> BistreResult<Option<BackgroundTaskRecord>> {
        let live_snap = {
            let guard = lock_or_recover(&self.state, "bg_task_get");
            guard
                .tasks
                .get(task_id)
                .map(|e| lock_or_recover(&e.snapshot, "bg_task_get_snap").clone())
        };
        let mut rec = match live_snap {
            Some(s) => s,
            None => match self.storage.get_background_task(task_id)? {
                Some(r) => r,
                None => return Ok(None),
            },
        };
        if let Some(path) = &rec.output_overflow_path {
            if let Some(bytes) = read_confined_task_log(&self.data_dir, path) {
                let text = String::from_utf8_lossy(&bytes);
                rec.output_tail = tail_utf8(&text, MAX_TASK_OUTPUT_TAIL_BYTES);
            } else {
                tracing::warn!(
                    task_id,
                    "background task overflow log unreadable or outside task_logs confinement"
                );
            }
        }
        if rec.output_tail.len() > MAX_TASK_OUTPUT_TAIL_BYTES {
            rec.output_tail = tail_utf8(&rec.output_tail, MAX_TASK_OUTPUT_TAIL_BYTES);
        }
        Ok(Some(rec))
    }

    /// Reads one task only when owned by `thread_id` (fail closed on cross-thread access).
    pub fn read_task_output_for_thread(
        &self,
        thread_id: &str,
        task_id: &str,
    ) -> BistreResult<Option<BackgroundTaskRecord>> {
        let Some(rec) = self.read_task_output(task_id)? else {
            return Ok(None);
        };
        if rec.thread_id != thread_id {
            return Err(thread_mismatch_err());
        }
        Ok(Some(rec))
    }

    #[cfg(test)]
    pub(crate) fn active_task_count(&self) -> usize {
        lock_or_recover(&self.state, "bg_tasks_active_count")
            .tasks
            .len()
    }

    #[cfg(test)]
    pub(crate) async fn wait_supervisors_idle(&self, timeout: Duration) -> bool {
        let mut supervisors = std::mem::take(&mut *lock_or_recover(
            &self.supervisors,
            "bg_task_supervisors_wait",
        ));
        drain_join_set(&mut supervisors, timeout, "background task supervisors").await
    }

    #[cfg(all(test, feature = "desktop-host"))]
    pub(crate) fn register_test_supervisor(
        &self,
        task_id: &str,
        thread_id: &str,
        run_id: &str,
        is_daemon: bool,
    ) -> supervisor::DelayedSupervisorHandle {
        launch::register_test_supervisor(self, task_id, thread_id, run_id, is_daemon)
    }
}

#[cfg(test)]
mod tests;
