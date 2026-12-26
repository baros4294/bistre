//! Event-driven background shell and async subagent task control plane.
//!
//! Commands that exceed `wait_ms` (or explicitly pass `background: true`) transition into a
//! contained OS process tracked here and persisted in SQLite `background_tasks`. While running,
//! the agent can end its turn immediately (zero polling, 0.0% idle CPU); the OS child-exit
//! future pushes a structured wakeup payload and wakes the thread's run loop reactively.

use std::{
    collections::HashMap,
    path::{Path, PathBuf},
    sync::{Arc, Mutex},
    time::Duration,
};
#[cfg(feature = "desktop-host")]
use std::{
    sync::atomic::{AtomicBool, Ordering},
    time::Instant,
};

use bistre_protocol::{
    BackgroundTaskRecord, BistreError, BistreResult, EngineEvent, lock_or_recover,
};
#[cfg(feature = "desktop-host")]
use bistre_protocol::{BackgroundTaskStatus, DiagnosticKey};
use bistre_storage::StorageHandle;
#[cfg(feature = "desktop-host")]
use tokio::io::AsyncWriteExt as _;
#[cfg(feature = "desktop-host")]
use tokio::sync::watch;
use tokio::sync::{Notify, broadcast, mpsc, oneshot};
#[cfg(feature = "desktop-host")]
use uuid::Uuid;

use crate::agent::bg_task_io::{MAX_TAIL_BYTES, drain_join_set, read_confined_task_log, tail_utf8};
#[cfg(feature = "desktop-host")]
use crate::agent::bg_task_io::{
    OutputAccumulator, compact_label, format_background_handle_output, format_sync_shell_output,
    pump_pipe, spill_overflow_log,
};
#[cfg(feature = "desktop-host")]
use crate::{
    events::emit,
    process_util::{
        ChildContainment, ContainedChild, ContainedStderr, ContainedStdin, ContainedStdioConfig,
        ContainedStdout, spawn_contained_with_stdio,
    },
    providers::until_cancelled,
};
use crate::{
    events::note_write, providers::AtomicStopSignal, tools::ToolExecutionOutput,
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
const STDIN_QUEUE_CAP: usize = 16;

/// Completed background task or async subagent payload delivered to wake up a paused run.
#[derive(Debug, Clone)]
pub(crate) struct CompletedWakeup {
    pub(crate) kind: WakeupKind,
    pub(crate) id: String,
    #[cfg(feature = "desktop-host")]
    pub(crate) label: String,
    #[cfg(feature = "desktop-host")]
    pub(crate) status: BackgroundTaskStatus,
    #[cfg(feature = "desktop-host")]
    pub(crate) exit_code: Option<i32>,
    #[cfg(feature = "desktop-host")]
    pub(crate) duration_ms: i64,
    #[cfg(feature = "desktop-host")]
    pub(crate) output_tail: String,
    #[cfg(feature = "desktop-host")]
    pub(crate) overflow_path: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WakeupKind {
    #[cfg(feature = "desktop-host")]
    Shell,
}

impl CompletedWakeup {
    /// Formats a bounded, objective completion summary injected into the resumed turn.
    #[must_use]
    pub(crate) fn format_prompt_block(&self) -> String {
        #[cfg(not(feature = "desktop-host"))]
        {
            match self.kind {}
        }
        #[cfg(feature = "desktop-host")]
        {
            let kind_str = match self.kind {
                WakeupKind::Shell => "Background shell task",
            };
            let exit_part = self
                .exit_code
                .map_or_else(String::new, |c| format!(" (exit code {c})"));
            let mut out = format!(
                "[{kind_str} finished: {} ({}) | status: {}{exit_part} | {} ms]\n",
                self.label,
                self.id,
                self.status.as_str(),
                self.duration_ms
            );
            let tail = self.output_tail.trim();
            if tail.is_empty() {
                out.push_str("(no output)\n");
            } else {
                out.push_str(&crate::tools::untrusted::wrap_untrusted("shell", tail));
                out.push('\n');
            }
            if let Some(path) = &self.overflow_path {
                out.push_str("[Full log saved at ");
                out.push_str(path);
                out.push_str("]\n");
            }
            out
        }
    }
}

struct LiveTaskEntry {
    thread_id: String,
    is_daemon: bool,
    kill_tx: Option<oneshot::Sender<()>>,
    stdin_tx: Option<mpsc::Sender<Vec<u8>>>,
    snapshot: Arc<Mutex<BackgroundTaskRecord>>,
}

#[derive(Default)]
struct ManagerState {
    tasks: HashMap<String, LiveTaskEntry>,
    wakeups: HashMap<String, Vec<CompletedWakeup>>,
    notifiers: HashMap<String, Arc<Notify>>,
    active_subagents: HashMap<String, usize>,
    thread_epochs: HashMap<String, u64>,
}

impl ManagerState {
    fn ensure_notifier(&mut self, thread_id: &str) -> Arc<Notify> {
        Arc::clone(
            self.notifiers
                .entry(thread_id.to_owned())
                .or_insert_with(|| Arc::new(Notify::new())),
        )
    }

    #[cfg(feature = "desktop-host")]
    fn ensure_thread_epoch(&mut self, thread_id: &str) -> u64 {
        *self.thread_epochs.entry(thread_id.to_owned()).or_insert(0)
    }

    #[cfg(feature = "desktop-host")]
    fn current_thread_epoch(&self, thread_id: &str) -> u64 {
        self.thread_epochs.get(thread_id).copied().unwrap_or(0)
    }

    fn advance_thread_epoch(&mut self, thread_id: &str) {
        let entry = self.thread_epochs.entry(thread_id.to_owned()).or_insert(0);
        *entry = entry.saturating_add(1);
    }

    fn advance_all_thread_epochs(&mut self) {
        for epoch in self.thread_epochs.values_mut() {
            *epoch = epoch.saturating_add(1);
        }
        for task in self.tasks.values() {
            self.thread_epochs
                .entry(task.thread_id.clone())
                .or_insert(1);
        }
    }

    #[cfg(feature = "desktop-host")]
    fn push_wakeup(&mut self, thread_id: &str, wakeup: CompletedWakeup) -> Option<Arc<Notify>> {
        self.wakeups
            .entry(thread_id.to_owned())
            .or_default()
            .push(wakeup);
        self.notifiers.get(thread_id).cloned()
    }
}

fn thread_mismatch_err() -> BistreError {
    crate::tool_spill::err_tier("task_thread_mismatch")
}

fn task_not_running_err() -> BistreError {
    crate::tool_spill::err_not_found("task_not_running")
}

#[cfg(feature = "desktop-host")]
fn persist_and_emit(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    tag: &'static str,
    task: BackgroundTaskRecord,
) {
    note_write(tag, storage.upsert_background_task(task.clone()));
    emit(events_tx, EngineEvent::BackgroundTaskUpdated { task });
}

fn send_kills(killers: Vec<oneshot::Sender<()>>, reason: &str) {
    for tx in killers {
        if tx.send(()).is_err() {
            tracing::debug!("{reason}");
        }
    }
}

/// Process-wide coordinator for contained background shell commands.
pub struct BackgroundTaskManager {
    data_dir: PathBuf,
    storage: Arc<StorageHandle>,
    #[cfg(feature = "desktop-host")]
    events_tx: broadcast::Sender<EngineEvent>,
    state: Arc<Mutex<ManagerState>>,
    supervisors: Mutex<tokio::task::JoinSet<()>>,
}

impl std::fmt::Debug for BackgroundTaskManager {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("BackgroundTaskManager")
            .field("data_dir", &self.data_dir)
            .finish_non_exhaustive()
    }
}

impl BackgroundTaskManager {
    pub fn new(
        data_dir: PathBuf,
        storage: Arc<StorageHandle>,
        events_tx: broadcast::Sender<EngineEvent>,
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
            supervisors: Mutex::new(tokio::task::JoinSet::new()),
        }
    }

    /// Returns the thread-scoped wakeup notifier (created lazily).
    pub(crate) fn wakeup_notifier(&self, thread_id: &str) -> Arc<Notify> {
        lock_or_recover(&self.state, "bg_tasks_notifier").ensure_notifier(thread_id)
    }

    /// Whether `thread_id` has any running non-daemon shell tasks or async subagents.
    pub(crate) fn has_active_non_daemon_tasks(&self, thread_id: &str) -> bool {
        let g = lock_or_recover(&self.state, "bg_tasks_active");
        g.tasks
            .values()
            .any(|t| t.thread_id == thread_id && !t.is_daemon)
            || g.active_subagents.get(thread_id).copied().unwrap_or(0) > 0
    }

    /// Whether `thread_id` has any live or persisted background tasks (used to gate `task_control`).
    pub(crate) fn has_any_tasks(&self, thread_id: &str) -> bool {
        let live = lock_or_recover(&self.state, "bg_tasks_any")
            .tasks
            .values()
            .any(|t| t.thread_id == thread_id);
        live || self
            .storage
            .list_background_tasks(Some(thread_id), 1)
            .is_ok_and(|rows| !rows.is_empty())
    }

    /// Drains all completed background wakeups queued for `thread_id`.
    pub(crate) fn drain_wakeups(&self, thread_id: &str) -> Vec<CompletedWakeup> {
        let mut guard = lock_or_recover(&self.state, "bg_tasks_drain");
        guard.wakeups.remove(thread_id).unwrap_or_default()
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
        {
            self.ensure_thread_task_capacity(thread_id)?;

            let raw_id = Uuid::now_v7().simple().to_string();
            let task_id = format!("task_{}", raw_id.get(..12).unwrap_or(&raw_id));
            let clean_label = label
                .map(str::trim)
                .filter(|s| !s.is_empty())
                .map_or_else(|| compact_label(command), ToOwned::to_owned);
            let started_at_ms = utc_now_unix_ms();
            let started = Instant::now();

            let (mut child, containment) = spawn_piped_shell_child(command, root_path)?;

            let child_stdin = child.stdin.take();
            let child_stdout = child.stdout.take();
            let child_stderr = child.stderr.take();

            let (snapshot, promoted, thread_epoch, kill_rx, done_tx, done_rx) = self
                .register_live_task(
                    &task_id,
                    thread_id,
                    run_id,
                    &clean_label,
                    command,
                    is_daemon,
                    force_background,
                    started_at_ms,
                    child_stdin,
                );

            let sup_ctx = SupervisorContext {
                storage: Arc::clone(&self.storage),
                events_tx: self.events_tx.clone(),
                state: Arc::clone(&self.state),
                task_id: task_id.clone(),
                thread_id: thread_id.to_owned(),
                thread_epoch,
                is_daemon,
                started,
                snapshot: Arc::clone(&snapshot),
                promoted: Arc::clone(&promoted),
                log_dir: self.data_dir.join("task_logs"),
                done_tx,
            };
            spawn_task_supervisor(
                &self.supervisors,
                sup_ctx,
                child,
                containment,
                child_stdout,
                child_stderr,
                kill_rx,
            );

            if !force_background
                && wait_ms > 0
                && let Some(sync_out) = self
                    .wait_for_sync_window(
                        &task_id,
                        &clean_label,
                        wait_ms,
                        started,
                        cancel_flag,
                        &snapshot,
                        &promoted,
                        done_rx,
                    )
                    .await?
            {
                return Ok(sync_out);
            }

            let live_tail = lock_or_recover(&snapshot, "bg_task_tail_read")
                .output_tail
                .clone();
            Ok(format_background_handle_output(
                &task_id,
                &clean_label,
                is_daemon,
                &live_tail,
                started,
            ))
        }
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

    #[cfg(feature = "desktop-host")]
    #[expect(
        clippy::too_many_arguments,
        clippy::type_complexity,
        reason = "Registers a new live background task, spawns stdin pump, and returns its handles."
    )]
    fn register_live_task(
        &self,
        task_id: &str,
        thread_id: &str,
        run_id: &str,
        clean_label: &str,
        command: &str,
        is_daemon: bool,
        force_background: bool,
        started_at_ms: i64,
        child_stdin: Option<ContainedStdin>,
    ) -> (
        Arc<Mutex<BackgroundTaskRecord>>,
        Arc<AtomicBool>,
        u64,
        oneshot::Receiver<()>,
        watch::Sender<bool>,
        watch::Receiver<bool>,
    ) {
        let initial_record = BackgroundTaskRecord {
            id: task_id.to_owned(),
            thread_id: thread_id.to_owned(),
            run_id: Some(run_id.to_owned()),
            label: clean_label.to_owned(),
            command: command.to_owned(),
            status: BackgroundTaskStatus::Running,
            is_daemon,
            exit_code: None,
            output_tail: String::new(),
            output_overflow_path: None,
            started_at_ms,
            finished_at_ms: None,
        };
        let snapshot = Arc::new(Mutex::new(initial_record.clone()));
        let promoted = Arc::new(AtomicBool::new(force_background));
        let (kill_tx, kill_rx) = oneshot::channel();
        let (stdin_tx, mut stdin_rx) = mpsc::channel::<Vec<u8>>(STDIN_QUEUE_CAP);
        let (done_tx, done_rx) = watch::channel(false);

        let thread_epoch = {
            let mut guard = lock_or_recover(&self.state, "bg_tasks_insert");
            // register wakeup notifier and capture epoch BEFORE persisting task state or spawning supervisor.
            guard.ensure_notifier(thread_id);
            let epoch = guard.ensure_thread_epoch(thread_id);
            guard.tasks.insert(
                task_id.to_owned(),
                LiveTaskEntry {
                    thread_id: thread_id.to_owned(),
                    is_daemon,
                    kill_tx: Some(kill_tx),
                    stdin_tx: Some(stdin_tx),
                    snapshot: Arc::clone(&snapshot),
                },
            );
            epoch
        };

        if force_background {
            persist_and_emit(
                &self.storage,
                &self.events_tx,
                "bg_task_upsert",
                initial_record,
            );
        }

        if let Some(mut stdin) = child_stdin {
            tokio::spawn(async move {
                while let Some(bytes) = stdin_rx.recv().await {
                    if stdin.write_all(&bytes).await.is_err() || stdin.flush().await.is_err() {
                        break;
                    }
                }
            });
        }
        (snapshot, promoted, thread_epoch, kill_rx, done_tx, done_rx)
    }

    #[cfg(feature = "desktop-host")]
    #[expect(
        clippy::too_many_arguments,
        reason = "Coordinates wait timeout, cancellation, and background promotion state."
    )]
    async fn wait_for_sync_window(
        &self,
        task_id: &str,
        clean_label: &str,
        wait_ms: u64,
        started: Instant,
        cancel_flag: &Arc<AtomicStopSignal>,
        snapshot: &Arc<Mutex<BackgroundTaskRecord>>,
        promoted: &Arc<AtomicBool>,
        mut done_rx: watch::Receiver<bool>,
    ) -> BistreResult<Option<ToolExecutionOutput>> {
        let mut kill_guard = SyncTaskKillGuard {
            manager: self,
            task_id,
            armed: true,
        };
        let wait_dur = Duration::from_millis(wait_ms.min(MAX_SHELL_WAIT_MS));
        let finished_sync = tokio::select! {
            _ = done_rx.changed() => *done_rx.borrow(),
            () = tokio::time::sleep(wait_dur) => false,
            () = until_cancelled(cancel_flag) => false,
        };
        if finished_sync {
            kill_guard.disarm();
            let rec = lock_or_recover(snapshot, "bg_task_sync_read").clone();
            return Ok(Some(format_sync_shell_output(rec, clean_label, started)));
        }
        if cancel_flag.is_stopped() {
            return Err(BistreError::new(DiagnosticKey::RunInterrupted));
        }
        // coordinate promotion with `finalize_supervised_task` under `self.state` so a task
        // that finishes right after the select! timeout cannot lose its completion/wakeup.
        let live_rec = {
            let _state_guard = lock_or_recover(&self.state, "bg_task_promote_handoff");
            let rec = lock_or_recover(snapshot, "bg_task_promote").clone();
            if rec.finished_at_ms.is_some() {
                kill_guard.disarm();
                return Ok(Some(format_sync_shell_output(rec, clean_label, started)));
            }
            promoted.store(true, Ordering::SeqCst);
            kill_guard.disarm();
            rec
        };
        persist_and_emit(&self.storage, &self.events_tx, "bg_task_promote", live_rec);
        Ok(None)
    }

    /// Sends UTF-8 input only when `task_id` is owned by `thread_id` (fail closed on mismatch).
    pub async fn send_input_for_thread(
        &self,
        thread_id: &str,
        task_id: &str,
        input: &str,
    ) -> BistreResult<()> {
        let tx = {
            let guard = lock_or_recover(&self.state, "bg_task_stdin_owned");
            let entry = guard.tasks.get(task_id).ok_or_else(task_not_running_err)?;
            if entry.thread_id != thread_id {
                return Err(thread_mismatch_err());
            }
            entry.stdin_tx.clone()
        }
        .ok_or_else(task_not_running_err)?;
        tx.send(input.as_bytes().to_vec())
            .await
            .map_err(|_| crate::tool_spill::err_internal("task_stdin_closed"))
    }

    fn kill_task_inner(&self, thread_id: Option<&str>, task_id: &str) -> BistreResult<bool> {
        let kill_tx = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill");
            let Some(entry) = guard.tasks.get_mut(task_id) else {
                return Ok(false);
            };
            if thread_id.is_some_and(|tid| entry.thread_id != tid) {
                return Err(thread_mismatch_err());
            }
            entry.kill_tx.take()
        };
        Ok(kill_tx.is_some_and(|tx| tx.send(()).is_ok()))
    }

    /// Terminates one running background task and its entire process tree.
    pub(crate) fn kill_task(&self, task_id: &str) -> bool {
        self.kill_task_inner(None, task_id).unwrap_or(false)
    }

    /// Terminates a running task only when owned by `thread_id`.
    pub fn kill_task_for_thread(&self, thread_id: &str, task_id: &str) -> BistreResult<bool> {
        self.kill_task_inner(Some(thread_id), task_id)
    }

    fn kill_matching(&self, thread_id: Option<&str>, reason: &str) {
        let killers: Vec<oneshot::Sender<()>> = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill_batch");
            if let Some(tid) = thread_id {
                guard.advance_thread_epoch(tid);
                guard.wakeups.remove(tid);
                guard.notifiers.remove(tid);
                guard.active_subagents.remove(tid);
            } else {
                guard.advance_all_thread_epochs();
                guard.wakeups.clear();
                guard.notifiers.clear();
                guard.active_subagents.clear();
            }
            guard
                .tasks
                .values_mut()
                .filter(|e| thread_id.is_none_or(|tid| e.thread_id == tid))
                .filter_map(|e| e.kill_tx.take())
                .collect()
        };
        send_kills(killers, reason);
    }

    /// Terminates all background tasks owned by `thread_id` (used on Stop / delete chat).
    pub(crate) fn kill_thread_tasks(&self, thread_id: &str) {
        self.kill_matching(
            Some(thread_id),
            "background task already exited before thread kill",
        );
    }

    /// Terminates every running background task during engine shutdown.
    pub fn kill_all(&self) {
        self.kill_matching(None, "background task already exited before shutdown");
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
        }
        Ok(records)
    }

    /// Reads one task's latest metadata and captured output tail (confined strictly to `task_logs`).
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
        if let Some(path) = &rec.output_overflow_path
            && let Some(bytes) = read_confined_task_log(&self.data_dir, path)
        {
            let text = String::from_utf8_lossy(&bytes);
            rec.output_tail = tail_utf8(&text, MAX_TAIL_BYTES * 4);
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

    #[cfg(feature = "desktop-host")]
    fn ensure_thread_task_capacity(&self, thread_id: &str) -> BistreResult<()> {
        let active = lock_or_recover(&self.state, "bg_tasks_cap")
            .tasks
            .values()
            .filter(|t| t.thread_id == thread_id)
            .count();
        if active >= MAX_ACTIVE_TASKS_PER_THREAD {
            return Err(crate::tool_spill::err_invalid("bg_task_limit_reached"));
        }
        Ok(())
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
    ) -> DelayedSupervisorHandle {
        let (snapshot, promoted, thread_epoch, kill_rx, done_tx, _done_rx) = self
            .register_live_task(
                task_id,
                thread_id,
                run_id,
                "Test task",
                "echo test",
                is_daemon,
                true,
                utc_now_unix_ms(),
                None,
            );
        DelayedSupervisorHandle {
            ctx: SupervisorContext {
                storage: Arc::clone(&self.storage),
                events_tx: self.events_tx.clone(),
                state: Arc::clone(&self.state),
                task_id: task_id.to_owned(),
                thread_id: thread_id.to_owned(),
                thread_epoch,
                is_daemon,
                started: Instant::now(),
                snapshot,
                promoted,
                log_dir: self.data_dir.join("task_logs"),
                done_tx,
            },
            kill_rx,
        }
    }
}

#[cfg(all(test, feature = "desktop-host"))]
pub(crate) struct DelayedSupervisorHandle {
    ctx: SupervisorContext,
    pub(crate) kill_rx: oneshot::Receiver<()>,
}

#[cfg(all(test, feature = "desktop-host"))]
impl DelayedSupervisorHandle {
    pub(crate) fn finalize_with(
        self,
        status: BackgroundTaskStatus,
        exit_code: Option<i32>,
        tail: &str,
    ) {
        finalize_supervised_task(
            &self.ctx,
            SupervisedResult {
                status,
                exit_code,
                tail: tail.to_owned(),
                overflow_path: None,
            },
        );
    }
}

/// Kill-on-drop guard for synchronous shell waits; disarms on normal completion or promotion.
#[cfg(feature = "desktop-host")]
struct SyncTaskKillGuard<'a> {
    manager: &'a BackgroundTaskManager,
    task_id: &'a str,
    armed: bool,
}

#[cfg(feature = "desktop-host")]
impl SyncTaskKillGuard<'_> {
    fn disarm(&mut self) {
        self.armed = false;
    }
}

#[cfg(feature = "desktop-host")]
impl Drop for SyncTaskKillGuard<'_> {
    fn drop(&mut self) {
        if self.armed {
            self.manager.kill_task(self.task_id);
        }
    }
}

#[cfg(feature = "desktop-host")]
fn spawn_piped_shell_child(
    command: &str,
    root_path: &Path,
) -> BistreResult<(ContainedChild, ChildContainment)> {
    let (mut cmd, _shell) =
        crate::agent::shell_exec::build_shell_or_direct_command(command, root_path);
    spawn_contained_with_stdio(&mut cmd, ContainedStdioConfig::ALL_PIPED)
        .map_err(|_| crate::tool_spill::err_internal("bg_shell_spawn"))
}

#[cfg(feature = "desktop-host")]
struct SupervisedResult {
    status: BackgroundTaskStatus,
    exit_code: Option<i32>,
    tail: String,
    overflow_path: Option<String>,
}

#[cfg(feature = "desktop-host")]
struct SupervisorContext {
    storage: Arc<StorageHandle>,
    events_tx: broadcast::Sender<EngineEvent>,
    state: Arc<Mutex<ManagerState>>,
    task_id: String,
    thread_id: String,
    thread_epoch: u64,
    is_daemon: bool,
    started: Instant,
    snapshot: Arc<Mutex<BackgroundTaskRecord>>,
    promoted: Arc<AtomicBool>,
    log_dir: PathBuf,
    done_tx: watch::Sender<bool>,
}

#[cfg(feature = "desktop-host")]
fn finalize_supervised_task(ctx: &SupervisorContext, result: SupervisedResult) {
    let finished_at_ms = utc_now_unix_ms();
    let duration_ms = i64::try_from(ctx.started.elapsed().as_millis()).unwrap_or(i64::MAX);
    // acquire `ctx.state` BEFORE updating `snapshot` and reading `promoted` so the
    // handoff with `wait_for_sync_window` is atomic and never loses a promotion or wakeup.
    let (final_record, was_promoted, notify) = {
        let mut guard = lock_or_recover(&ctx.state, "bg_task_remove");
        let final_record = {
            let mut rec = lock_or_recover(&ctx.snapshot, "bg_task_finalize");
            rec.status = result.status;
            rec.exit_code = result.exit_code;
            rec.output_tail = result.tail;
            rec.output_overflow_path = result.overflow_path;
            rec.finished_at_ms = Some(finished_at_ms);
            rec.clone()
        };
        let was_promoted = ctx.promoted.load(Ordering::SeqCst);
        guard.tasks.remove(&ctx.task_id);
        let epoch_matches = guard.current_thread_epoch(&ctx.thread_id) == ctx.thread_epoch;
        let notify = (was_promoted && !ctx.is_daemon && epoch_matches)
            .then(|| {
                guard.push_wakeup(
                    &ctx.thread_id,
                    CompletedWakeup {
                        kind: WakeupKind::Shell,
                        id: final_record.id.clone(),
                        label: final_record.label.clone(),
                        status: final_record.status,
                        exit_code: final_record.exit_code,
                        duration_ms,
                        output_tail: final_record.output_tail.clone(),
                        overflow_path: final_record.output_overflow_path.clone(),
                    },
                )
            })
            .flatten();
        (final_record, was_promoted, notify)
    };

    if was_promoted {
        persist_and_emit(
            &ctx.storage,
            &ctx.events_tx,
            "bg_task_upsert_done",
            final_record,
        );
    }
    if ctx.done_tx.send(true).is_err() {
        tracing::debug!(task_id = %ctx.task_id, "sync wait caller already moved to background");
    }
    if let Some(n) = notify {
        n.notify_one();
    }
}

#[cfg(feature = "desktop-host")]
#[expect(
    clippy::too_many_arguments,
    reason = "Tracks child supervisor task in JoinSet with explicit containment and pipe handles."
)]
fn spawn_task_supervisor(
    supervisors: &Mutex<tokio::task::JoinSet<()>>,
    sup_ctx: SupervisorContext,
    child: ContainedChild,
    containment: ChildContainment,
    child_stdout: Option<ContainedStdout>,
    child_stderr: Option<ContainedStderr>,
    kill_rx: oneshot::Receiver<()>,
) {
    let mut set = lock_or_recover(supervisors, "bg_task_supervisors");
    while set.try_join_next().is_some() {}
    set.spawn(async move {
        let result = supervise_child(
            &sup_ctx,
            child,
            containment,
            child_stdout,
            child_stderr,
            kill_rx,
        )
        .await;
        finalize_supervised_task(&sup_ctx, result);
    });
}

#[cfg(feature = "desktop-host")]
async fn supervise_child(
    ctx: &SupervisorContext,
    mut child: ContainedChild,
    containment: ChildContainment,
    stdout: Option<ContainedStdout>,
    stderr: Option<ContainedStderr>,
    mut kill_rx: oneshot::Receiver<()>,
) -> SupervisedResult {
    let (chunk_tx, mut chunk_rx) = mpsc::channel::<Vec<u8>>(64);
    let out_task = tokio::spawn(pump_pipe(stdout, chunk_tx.clone()));
    let err_task = tokio::spawn(pump_pipe(stderr, chunk_tx));

    let mut output = OutputAccumulator::new();
    let mut killed = false;
    let mut exit_code: Option<i32> = None;
    let mut child_done = false;
    let mut pipes_done = false;

    while !(child_done && pipes_done) {
        tokio::select! {
            _ = &mut kill_rx, if !killed => {
                killed = true;
                if !containment.kill_tree() {
                    tracing::debug!("background task had no containment tree to terminate");
                }
                if let Err(err) = child.kill().await {
                    tracing::debug!(%err, "background child already exited on kill");
                }
            }
            wait_res = child.wait(), if !child_done => {
                child_done = true;
                match wait_res {
                    Ok(status) => exit_code = status.code(),
                    Err(err) => tracing::warn!(%err, "background child wait failed"),
                }
            }
            maybe_chunk = chunk_rx.recv(), if !pipes_done => {
                match maybe_chunk {
                    Some(bytes) => output.ingest(
                        &bytes,
                        &ctx.snapshot,
                        &ctx.promoted,
                        &ctx.storage,
                        &ctx.events_tx,
                    ),
                    None => pipes_done = true,
                }
            }
        }
    }

    if let Err(err) = out_task.await {
        tracing::debug!(%err, "stdout pump task ended abnormally");
    }
    if let Err(err) = err_task.await {
        tracing::debug!(%err, "stderr pump task ended abnormally");
    }
    drop(containment);

    let log_path = ctx.log_dir.join(format!("{}.log", ctx.task_id));
    let overflow_path = spill_overflow_log(
        output.full_log,
        ctx.promoted.load(Ordering::Relaxed),
        &log_path,
    )
    .await;

    let status = if killed {
        BackgroundTaskStatus::Killed
    } else if exit_code == Some(0) {
        BackgroundTaskStatus::Completed
    } else {
        BackgroundTaskStatus::Failed
    };

    SupervisedResult {
        status,
        exit_code,
        tail: output.ring,
        overflow_path,
    }
}

#[cfg(test)]
#[path = "bg_tasks_tests.rs"]
mod tests;
