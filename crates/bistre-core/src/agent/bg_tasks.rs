//! Event-driven background shell and async subagent task control plane.
//!
//! Commands that exceed `wait_ms` (or explicitly pass `background: true`) transition into a
//! contained OS process tracked here and persisted in SQLite `background_tasks`. While running,
//! the agent can end its turn immediately (zero polling, 0.0% idle CPU); the OS child-exit
//! future pushes a structured wakeup payload and wakes the thread's run loop reactively.

use std::collections::HashMap;
use std::path::{Path, PathBuf};
use std::process::Stdio;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, Instant};

use bistre_protocol::{
    BackgroundTaskRecord, BackgroundTaskStatus, BistreError, BistreResult, DiagnosticKey,
    EngineEvent, ToolRiskTier, lock_or_recover,
};
use bistre_storage::StorageHandle;
use tokio::io::AsyncWriteExt as _;
use tokio::sync::{Notify, broadcast, mpsc, oneshot, watch};
use uuid::Uuid;

use crate::agent::bg_task_io::{
    MAX_TAIL_BYTES, OutputAccumulator, compact_label, pump_pipe, read_confined_task_log,
    spill_overflow_log, tail_utf8,
};
use crate::events::{emit, note_write};
use crate::process_util::spawn_contained;
use crate::providers::until_cancelled;
use crate::tools::ToolExecutionOutput;
use crate::turn_context::utc_now_unix_ms;

/// Maximum concurrent running background tasks per chat thread.
pub(crate) const MAX_ACTIVE_TASKS_PER_THREAD: usize = 8;
/// Default synchronous wait before auto-backgrounding a shell command (ms).
pub(crate) const DEFAULT_SHELL_WAIT_MS: u64 = 60_000;
/// Maximum allowed `wait_ms` before auto-backgrounding (ms).
pub(crate) const MAX_SHELL_WAIT_MS: u64 = 120_000;
/// Maximum reactive auto-wakeups allowed per user prompt before yielding back to the user.
pub(crate) const MAX_REACTIVE_WAKEUPS: u32 = 16;
/// Bounded stdin message queue depth per running task.
const STDIN_QUEUE_CAP: usize = 16;

/// Completed background task or async subagent payload delivered to wake up a paused run.
#[derive(Debug, Clone)]
pub(crate) struct CompletedWakeup {
    pub(crate) kind: WakeupKind,
    pub(crate) id: String,
    pub(crate) label: String,
    pub(crate) status: BackgroundTaskStatus,
    pub(crate) exit_code: Option<i32>,
    pub(crate) duration_ms: i64,
    pub(crate) output_tail: String,
    pub(crate) overflow_path: Option<String>,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WakeupKind {
    Shell,
    Subagent,
}

impl CompletedWakeup {
    /// Formats a bounded, objective completion summary injected into the resumed turn.
    #[must_use]
    pub(crate) fn format_prompt_block(&self) -> String {
        let kind_str = match self.kind {
            WakeupKind::Shell => "Background shell task",
            WakeupKind::Subagent => "Background subagent",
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
            out.push_str(tail);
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
}

/// RAII guard for one active async subagent on `thread_id` (`A-037`).
/// Decrements `active_subagents` automatically on drop even if the spawned task panics or is aborted.
pub(crate) struct AsyncSubagentGuard {
    state: Arc<Mutex<ManagerState>>,
    thread_id: String,
    active: bool,
}

impl AsyncSubagentGuard {
    /// Completes the async subagent, decrementing `active_subagents`, queuing `wakeup`, and notifying.
    pub(crate) fn finish_with_wakeup(mut self, wakeup: CompletedWakeup) {
        self.active = false;
        let notify = {
            let mut guard = lock_or_recover(&self.state, "bg_subagent_done");
            decrement_subagent_count(&mut guard, &self.thread_id);
            guard
                .wakeups
                .entry(self.thread_id.clone())
                .or_default()
                .push(wakeup);
            guard.notifiers.get(&self.thread_id).cloned()
        };
        if let Some(n) = notify {
            n.notify_one();
        }
    }
}

impl Drop for AsyncSubagentGuard {
    fn drop(&mut self) {
        if !self.active {
            return;
        }
        self.active = false;
        let notify = {
            let mut guard = lock_or_recover(&self.state, "bg_subagent_drop");
            decrement_subagent_count(&mut guard, &self.thread_id);
            guard.notifiers.get(&self.thread_id).cloned()
        };
        if let Some(n) = notify {
            n.notify_one();
        }
    }
}

fn decrement_subagent_count(guard: &mut ManagerState, thread_id: &str) {
    if let Some(count) = guard.active_subagents.get_mut(thread_id) {
        *count = count.saturating_sub(1);
        if *count == 0 {
            guard.active_subagents.remove(thread_id);
        }
    }
}

/// Process-wide coordinator for contained background shell commands and async subagents.
pub struct BackgroundTaskManager {
    data_dir: PathBuf,
    storage: Arc<StorageHandle>,
    events_tx: broadcast::Sender<EngineEvent>,
    state: Arc<Mutex<ManagerState>>,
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
        Self {
            data_dir,
            storage,
            events_tx,
            state: Arc::new(Mutex::new(ManagerState::default())),
        }
    }

    /// Returns the thread-scoped wakeup notifier (created lazily).
    pub(crate) fn wakeup_notifier(&self, thread_id: &str) -> Arc<Notify> {
        let mut guard = lock_or_recover(&self.state, "bg_tasks_notifier");
        Arc::clone(
            guard
                .notifiers
                .entry(thread_id.to_owned())
                .or_insert_with(|| Arc::new(Notify::new())),
        )
    }

    /// Whether `thread_id` has any running non-daemon shell tasks or async subagents.
    pub(crate) fn has_active_non_daemon_tasks(&self, thread_id: &str) -> bool {
        let guard = lock_or_recover(&self.state, "bg_tasks_active");
        let shell_active = guard
            .tasks
            .values()
            .any(|t| t.thread_id == thread_id && !t.is_daemon);
        let sub_active = guard.active_subagents.get(thread_id).copied().unwrap_or(0) > 0;
        shell_active || sub_active
    }

    /// Whether `thread_id` has any live or persisted background tasks (used to gate `task_control`).
    pub(crate) fn has_any_tasks(&self, thread_id: &str) -> bool {
        let live = {
            let guard = lock_or_recover(&self.state, "bg_tasks_any");
            guard.tasks.values().any(|t| t.thread_id == thread_id)
        };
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

    /// Tracks one async subagent starting on `thread_id`, registering the wakeup notifier BEFORE
    /// spawning (`R2-S3`) and returning an RAII drop guard (`A-037`).
    #[must_use]
    pub(crate) fn track_async_subagent_start(&self, thread_id: &str) -> AsyncSubagentGuard {
        {
            let mut guard = lock_or_recover(&self.state, "bg_subagent_start");
            guard
                .notifiers
                .entry(thread_id.to_owned())
                .or_insert_with(|| Arc::new(Notify::new()));
            let count = guard
                .active_subagents
                .entry(thread_id.to_owned())
                .or_insert(0);
            *count = count.saturating_add(1);
        }
        AsyncSubagentGuard {
            state: Arc::clone(&self.state),
            thread_id: thread_id.to_owned(),
            active: true,
        }
    }

    /// Spawns a contained shell command. If `!force_background` and the command exits within
    /// `wait_ms`, returns the complete result synchronously; otherwise promotes it to a persisted
    /// background task that wakes the run reactively upon exit.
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
        cancel_flag: &Arc<AtomicBool>,
    ) -> BistreResult<ToolExecutionOutput> {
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

        let (snapshot, promoted, kill_rx, done_tx, done_rx) = self.register_live_task(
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
            is_daemon,
            started,
            snapshot: Arc::clone(&snapshot),
            promoted: Arc::clone(&promoted),
            log_dir: self.data_dir.join("task_logs"),
            done_tx,
        };
        spawn_task_supervisor(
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
        child_stdin: Option<tokio::process::ChildStdin>,
    ) -> (
        Arc<Mutex<BackgroundTaskRecord>>,
        Arc<AtomicBool>,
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

        {
            let mut guard = lock_or_recover(&self.state, "bg_tasks_insert");
            // R2-S3: register wakeup notifier BEFORE persisting task state or spawning supervisor.
            guard
                .notifiers
                .entry(thread_id.to_owned())
                .or_insert_with(|| Arc::new(Notify::new()));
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
        }

        if force_background {
            note_write(
                "bg_task_upsert",
                self.storage.upsert_background_task(initial_record.clone()),
            );
            emit(
                &self.events_tx,
                EngineEvent::BackgroundTaskUpdated {
                    task: initial_record,
                },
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
        (snapshot, promoted, kill_rx, done_tx, done_rx)
    }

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
        cancel_flag: &Arc<AtomicBool>,
        snapshot: &Arc<Mutex<BackgroundTaskRecord>>,
        promoted: &Arc<AtomicBool>,
        mut done_rx: watch::Receiver<bool>,
    ) -> BistreResult<Option<ToolExecutionOutput>> {
        let wait_dur = Duration::from_millis(wait_ms.min(MAX_SHELL_WAIT_MS));
        let finished_sync = tokio::select! {
            _ = done_rx.changed() => *done_rx.borrow(),
            () = tokio::time::sleep(wait_dur) => false,
            () = until_cancelled(cancel_flag) => {
                self.kill_task(task_id);
                false
            }
        };
        if finished_sync {
            let rec = lock_or_recover(snapshot, "bg_task_sync_read").clone();
            return Ok(Some(format_sync_shell_output(rec, clean_label, started)));
        }
        if cancel_flag.load(Ordering::SeqCst) {
            return Err(BistreError::new(DiagnosticKey::RunInterrupted));
        }
        // R2-S3: coordinate promotion with `finalize_supervised_task` under `self.state` so a task
        // that finishes right after the select! timeout cannot lose its completion/wakeup.
        let live_rec = {
            let _state_guard = lock_or_recover(&self.state, "bg_task_promote_handoff");
            let rec = lock_or_recover(snapshot, "bg_task_promote").clone();
            if rec.finished_at_ms.is_some() {
                return Ok(Some(format_sync_shell_output(rec, clean_label, started)));
            }
            promoted.store(true, Ordering::SeqCst);
            rec
        };
        note_write(
            "bg_task_promote",
            self.storage.upsert_background_task(live_rec.clone()),
        );
        emit(
            &self.events_tx,
            EngineEvent::BackgroundTaskUpdated { task: live_rec },
        );
        Ok(None)
    }

    /// Sends UTF-8 input only when `task_id` is owned by `thread_id` (fail closed on mismatch, `A-053`).
    pub async fn send_input_for_thread(
        &self,
        thread_id: &str,
        task_id: &str,
        input: &str,
    ) -> BistreResult<()> {
        let tx = {
            let guard = lock_or_recover(&self.state, "bg_task_stdin_owned");
            let entry = guard.tasks.get(task_id).ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "task_not_running")
            })?;
            if entry.thread_id != thread_id {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ToolTierBlocked,
                    "task_thread_mismatch",
                ));
            }
            entry.stdin_tx.clone()
        }
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::StorageNotFound, "task_not_running")
        })?;
        tx.send(input.as_bytes().to_vec()).await.map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "task_stdin_closed")
        })
    }

    /// Terminates one running background task and its entire process tree.
    pub(crate) fn kill_task(&self, task_id: &str) -> bool {
        let kill_tx = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill");
            guard.tasks.get_mut(task_id).and_then(|e| e.kill_tx.take())
        };
        kill_tx.is_some_and(|tx| tx.send(()).is_ok())
    }

    /// Terminates a running task only when owned by `thread_id` (`A-053`).
    pub fn kill_task_for_thread(&self, thread_id: &str, task_id: &str) -> BistreResult<bool> {
        let kill_tx = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill_owned");
            let Some(entry) = guard.tasks.get_mut(task_id) else {
                return Ok(false);
            };
            if entry.thread_id != thread_id {
                return Err(BistreError::with_detail(
                    DiagnosticKey::ToolTierBlocked,
                    "task_thread_mismatch",
                ));
            }
            entry.kill_tx.take()
        };
        Ok(kill_tx.is_some_and(|tx| tx.send(()).is_ok()))
    }

    /// Terminates all background tasks owned by `thread_id` (used on Stop / delete chat).
    pub(crate) fn kill_thread_tasks(&self, thread_id: &str) {
        let killers: Vec<oneshot::Sender<()>> = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill_thread");
            guard.wakeups.remove(thread_id);
            guard.notifiers.remove(thread_id);
            guard.active_subagents.remove(thread_id);
            guard
                .tasks
                .values_mut()
                .filter(|e| e.thread_id == thread_id)
                .filter_map(|e| e.kill_tx.take())
                .collect()
        };
        for tx in killers {
            if tx.send(()).is_err() {
                tracing::debug!("background task already exited before thread kill");
            }
        }
    }

    /// Terminates every running background task during engine shutdown.
    pub fn kill_all(&self) {
        let killers: Vec<oneshot::Sender<()>> = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill_all");
            guard.wakeups.clear();
            guard
                .tasks
                .values_mut()
                .filter_map(|e| e.kill_tx.take())
                .collect()
        };
        for tx in killers {
            if tx.send(()).is_err() {
                tracing::debug!("background task already exited before shutdown");
            }
        }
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

    /// Reads one task's latest metadata and captured output tail (confined strictly to `task_logs`, `A-053`).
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

    /// Reads one task only when owned by `thread_id` (fail closed on cross-thread access, `A-053`).
    pub fn read_task_output_for_thread(
        &self,
        thread_id: &str,
        task_id: &str,
    ) -> BistreResult<Option<BackgroundTaskRecord>> {
        let Some(rec) = self.read_task_output(task_id)? else {
            return Ok(None);
        };
        if rec.thread_id != thread_id {
            return Err(BistreError::with_detail(
                DiagnosticKey::ToolTierBlocked,
                "task_thread_mismatch",
            ));
        }
        Ok(Some(rec))
    }

    fn ensure_thread_task_capacity(&self, thread_id: &str) -> BistreResult<()> {
        let active = lock_or_recover(&self.state, "bg_tasks_cap")
            .tasks
            .values()
            .filter(|t| t.thread_id == thread_id)
            .count();
        if active >= MAX_ACTIVE_TASKS_PER_THREAD {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "bg_task_limit_reached",
            ));
        }
        Ok(())
    }
}

fn spawn_piped_shell_child(
    command: &str,
    root_path: &Path,
) -> BistreResult<(tokio::process::Child, crate::process_util::ChildContainment)> {
    let (mut cmd, _shell) =
        crate::agent::shell_exec::build_shell_or_direct_command(command, root_path);
    cmd.stdin(Stdio::piped())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped());
    spawn_contained(&mut cmd)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "bg_shell_spawn"))
}

struct SupervisedResult {
    status: BackgroundTaskStatus,
    exit_code: Option<i32>,
    tail: String,
    overflow_path: Option<String>,
}

struct SupervisorContext {
    storage: Arc<StorageHandle>,
    events_tx: broadcast::Sender<EngineEvent>,
    state: Arc<Mutex<ManagerState>>,
    task_id: String,
    thread_id: String,
    is_daemon: bool,
    started: Instant,
    snapshot: Arc<Mutex<BackgroundTaskRecord>>,
    promoted: Arc<AtomicBool>,
    log_dir: PathBuf,
    done_tx: watch::Sender<bool>,
}

fn finalize_supervised_task(ctx: &SupervisorContext, result: SupervisedResult) {
    let finished_at_ms = utc_now_unix_ms();
    let duration_ms = i64::try_from(ctx.started.elapsed().as_millis()).unwrap_or(i64::MAX);
    // R2-S3: acquire `ctx.state` BEFORE updating `snapshot` and reading `promoted` so the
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
        let notify = if was_promoted && !ctx.is_daemon {
            guard
                .wakeups
                .entry(ctx.thread_id.clone())
                .or_default()
                .push(CompletedWakeup {
                    kind: WakeupKind::Shell,
                    id: final_record.id.clone(),
                    label: final_record.label.clone(),
                    status: final_record.status,
                    exit_code: final_record.exit_code,
                    duration_ms,
                    output_tail: final_record.output_tail.clone(),
                    overflow_path: final_record.output_overflow_path.clone(),
                });
            guard.notifiers.get(&ctx.thread_id).cloned()
        } else {
            None
        };
        (final_record, was_promoted, notify)
    };

    if was_promoted {
        note_write(
            "bg_task_upsert_done",
            ctx.storage.upsert_background_task(final_record.clone()),
        );
        emit(
            &ctx.events_tx,
            EngineEvent::BackgroundTaskUpdated { task: final_record },
        );
    }
    if ctx.done_tx.send(true).is_err() {
        tracing::debug!(task_id = %ctx.task_id, "sync wait caller already moved to background");
    }
    if let Some(n) = notify {
        n.notify_one();
    }
}

fn spawn_task_supervisor(
    sup_ctx: SupervisorContext,
    child: tokio::process::Child,
    containment: crate::process_util::ChildContainment,
    child_stdout: Option<tokio::process::ChildStdout>,
    child_stderr: Option<tokio::process::ChildStderr>,
    kill_rx: oneshot::Receiver<()>,
) {
    tokio::spawn(async move {
        let log_path = sup_ctx.log_dir.join(format!("{}.log", sup_ctx.task_id));
        let result = supervise_child(
            child,
            containment,
            child_stdout,
            child_stderr,
            kill_rx,
            &sup_ctx.snapshot,
            &sup_ctx.promoted,
            &sup_ctx.storage,
            &sup_ctx.events_tx,
            &log_path,
        )
        .await;
        finalize_supervised_task(&sup_ctx, result);
    });
}

fn format_background_handle_output(
    task_id: &str,
    clean_label: &str,
    is_daemon: bool,
    live_tail: &str,
    started: Instant,
) -> ToolExecutionOutput {
    let mode_note = if is_daemon {
        "Daemon task is running in background (will stay alive until stopped)."
    } else {
        "Command is running in background. End your turn now without polling; Bistre will wake you automatically with the exit code and output when it finishes."
    };
    let mut msg =
        format!("Background task started: {task_id} ({clean_label})\nStatus: running\n{mode_note}");
    if !live_tail.trim().is_empty() {
        msg.push_str("\n\nInitial output:\n");
        msg.push_str(live_tail.trim());
    }
    ToolExecutionOutput {
        tool_name: "shell".to_owned(),
        risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
        ok: true,
        summary: format!("background: {clean_label}"),
        output_text: msg,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
        media_attachments: Vec::new(),
    }
}

fn format_sync_shell_output(
    rec: BackgroundTaskRecord,
    clean_label: &str,
    started: Instant,
) -> ToolExecutionOutput {
    let ok = rec.status == BackgroundTaskStatus::Completed;
    let code = rec.exit_code.unwrap_or(-1);
    let out_text = if rec.output_tail.trim().is_empty() {
        format!("(exit code {code})")
    } else {
        rec.output_tail
    };
    ToolExecutionOutput {
        tool_name: "shell".to_owned(),
        risk_tier: ToolRiskTier::Tier2ExternalSideEffect,
        ok,
        summary: format!("shell ({code}): {clean_label}"),
        output_text: out_text,
        diff_text: None,
        checkpoint_id: None,
        duration_ms: i64::try_from(started.elapsed().as_millis()).unwrap_or(i64::MAX),
        media_attachments: Vec::new(),
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Supervisor owns child pipes, containment guard, kill channel, and event/storage sinks."
)]
async fn supervise_child(
    mut child: tokio::process::Child,
    containment: crate::process_util::ChildContainment,
    stdout: Option<tokio::process::ChildStdout>,
    stderr: Option<tokio::process::ChildStderr>,
    mut kill_rx: oneshot::Receiver<()>,
    snapshot: &Arc<Mutex<BackgroundTaskRecord>>,
    promoted: &Arc<AtomicBool>,
    storage: &Arc<StorageHandle>,
    events_tx: &broadcast::Sender<EngineEvent>,
    log_path: &Path,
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
                        snapshot,
                        promoted,
                        storage,
                        events_tx,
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

    let overflow_path =
        spill_overflow_log(output.full_log, promoted.load(Ordering::Relaxed), log_path).await;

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
mod tests {
    use super::*;

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[tokio::test]
    async fn short_shell_command_completes_synchronously_without_backgrounding() -> TestResult {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bg.sqlite"))?;
        let thread =
            storage.create_thread(None, "bg", bistre_protocol::ThreadMode::Act, None, None)?;
        let (tx, _rx) = broadcast::channel(32);
        let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
        let cancel = Arc::new(AtomicBool::new(false));
        let out = mgr
            .run_or_background_shell(
                dir.path(),
                &thread.id,
                "run-1",
                "echo hello_sync",
                Some("Echo test"),
                10_000,
                false,
                false,
                &cancel,
            )
            .await?;
        assert!(out.ok);
        assert!(out.output_text.contains("hello_sync"));
        assert!(!mgr.has_active_non_daemon_tasks(&thread.id));
        assert_eq!(mgr.list_tasks(Some(&thread.id), 10)?.len(), 0);
        Ok(())
    }

    #[tokio::test]
    async fn background_shell_task_persists_and_delivers_reactive_wakeup() -> TestResult {
        let dir = tempfile::tempdir()?;
        let storage = StorageHandle::open(dir.path().join("bg2.sqlite"))?;
        let thread =
            storage.create_thread(None, "bg2", bistre_protocol::ThreadMode::Act, None, None)?;
        let (tx, _rx) = broadcast::channel(32);
        let mgr = BackgroundTaskManager::new(dir.path().to_path_buf(), Arc::clone(&storage), tx);
        let cancel = Arc::new(AtomicBool::new(false));
        let notifier = mgr.wakeup_notifier(&thread.id);

        let out = mgr
            .run_or_background_shell(
                dir.path(),
                &thread.id,
                "run-2",
                "echo wake_payload",
                Some("Background echo"),
                0,
                true,
                false,
                &cancel,
            )
            .await?;
        assert!(out.ok);
        assert!(out.output_text.contains("Background task started:"));

        let mut wakeups = mgr.drain_wakeups(&thread.id);
        if wakeups.is_empty() {
            tokio::time::timeout(Duration::from_secs(5), notifier.notified()).await?;
            wakeups = mgr.drain_wakeups(&thread.id);
        }
        let [wakeup] = wakeups.as_slice() else {
            return Err(format!("expected 1 wakeup, got {}", wakeups.len()).into());
        };
        assert_eq!(wakeup.status, BackgroundTaskStatus::Completed);
        assert!(wakeup.output_tail.contains("wake_payload"));

        let listed = mgr.list_tasks(Some(&thread.id), 10)?;
        let [item] = listed.as_slice() else {
            return Err(format!("expected 1 listed task, got {}", listed.len()).into());
        };
        assert_eq!(item.status, BackgroundTaskStatus::Completed);
        Ok(())
    }
}
