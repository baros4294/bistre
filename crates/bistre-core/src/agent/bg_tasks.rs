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
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::sync::{Notify, broadcast, mpsc, oneshot, watch};
use uuid::Uuid;

use crate::events::{emit, note_write};
use crate::process_util::{preferred_shell, shell_command, spawn_contained};
use crate::providers::until_cancelled;
use crate::tools::ToolExecutionOutput;
use crate::turn_context::utc_now_unix_ms;

/// Maximum concurrent running background tasks per chat thread.
pub(crate) const MAX_ACTIVE_TASKS_PER_THREAD: usize = 8;
/// Maximum UTF-8 bytes kept in the live `output_tail` column and event payload.
const MAX_TAIL_BYTES: usize = 16 * 1024;
/// Maximum total bytes captured to the task's overflow log file on disk.
const MAX_LOG_FILE_BYTES: usize = 2 * 1024 * 1024;
/// Minimum interval between progress broadcasts while a background task streams output.
const PROGRESS_THROTTLE: Duration = Duration::from_millis(500);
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

/// Process-wide coordinator for contained background shell commands and async subagents.
pub(crate) struct BackgroundTaskManager {
    data_dir: PathBuf,
    storage: Arc<StorageHandle>,
    events_tx: broadcast::Sender<EngineEvent>,
    state: Arc<Mutex<ManagerState>>,
}

impl BackgroundTaskManager {
    pub(crate) fn new(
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

    /// Tracks one async subagent starting on `thread_id`.
    pub(crate) fn track_async_subagent_start(&self, thread_id: &str) {
        let mut guard = lock_or_recover(&self.state, "bg_subagent_start");
        let count = guard
            .active_subagents
            .entry(thread_id.to_owned())
            .or_insert(0);
        *count = count.saturating_add(1);
    }

    /// Completes one async subagent on `thread_id`, queuing a reactive wakeup and notifying.
    pub(crate) fn record_async_subagent_done(&self, thread_id: &str, wakeup: CompletedWakeup) {
        let notify = {
            let mut guard = lock_or_recover(&self.state, "bg_subagent_done");
            if let Some(count) = guard.active_subagents.get_mut(thread_id) {
                *count = count.saturating_sub(1);
                if *count == 0 {
                    guard.active_subagents.remove(thread_id);
                }
            }
            guard
                .wakeups
                .entry(thread_id.to_owned())
                .or_default()
                .push(wakeup);
            guard.notifiers.get(thread_id).cloned()
        };
        if let Some(n) = notify {
            n.notify_one();
        }
    }

    /// Spawns a contained shell command. If `!force_background` and the command exits within
    /// `wait_ms`, returns the complete result synchronously; otherwise promotes it to a persisted
    /// background task that wakes the run reactively upon exit.
    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit immutable run context, command, wait policy, and cancel signal."
    )]
    pub(crate) async fn run_or_background_shell(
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
        let active_for_thread = {
            let guard = lock_or_recover(&self.state, "bg_tasks_cap");
            guard
                .tasks
                .values()
                .filter(|t| t.thread_id == thread_id)
                .count()
        };
        if active_for_thread >= MAX_ACTIVE_TASKS_PER_THREAD {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "bg_task_limit_reached",
            ));
        }

        let raw_id = Uuid::now_v7().simple().to_string();
        let task_id = format!("task_{}", raw_id.get(..12).unwrap_or(&raw_id));
        let clean_label = label
            .map(str::trim)
            .filter(|s| !s.is_empty())
            .map_or_else(|| compact_label(command), ToOwned::to_owned);
        let started_at_ms = utc_now_unix_ms();
        let started = Instant::now();

        let mut cmd = shell_command(preferred_shell(), command, root_path);
        cmd.stdin(Stdio::piped())
            .stdout(Stdio::piped())
            .stderr(Stdio::piped());

        let (mut child, containment) = spawn_contained(&mut cmd).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "bg_shell_spawn")
        })?;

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
        let wait_dur = Duration::from_millis(wait_ms.clamp(1_000, MAX_SHELL_WAIT_MS));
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
        promoted.store(true, Ordering::SeqCst);
        let live_rec = lock_or_recover(snapshot, "bg_task_promote").clone();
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

    /// Sends UTF-8 input bytes to a running task's stdin pipe.
    pub(crate) async fn send_input(&self, task_id: &str, input: &str) -> BistreResult<()> {
        let tx = {
            let guard = lock_or_recover(&self.state, "bg_task_stdin");
            guard.tasks.get(task_id).and_then(|e| e.stdin_tx.clone())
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

    /// Terminates all background tasks owned by `thread_id` (used on Stop / delete chat).
    pub(crate) fn kill_thread_tasks(&self, thread_id: &str) {
        let killers: Vec<oneshot::Sender<()>> = {
            let mut guard = lock_or_recover(&self.state, "bg_task_kill_thread");
            guard.wakeups.remove(thread_id);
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
    pub(crate) fn kill_all(&self) {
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

    /// Reads one task's latest metadata and captured output tail (or spilled log tail).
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
            && let Ok(bytes) = std::fs::read(path)
        {
            let text = String::from_utf8_lossy(&bytes);
            rec.output_tail = tail_utf8(&text, MAX_TAIL_BYTES * 4);
        }
        Ok(Some(rec))
    }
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
    let notify = {
        let mut guard = lock_or_recover(&ctx.state, "bg_task_remove");
        guard.tasks.remove(&ctx.task_id);
        if was_promoted && !ctx.is_daemon {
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
        }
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

struct OutputAccumulator {
    full_log: Vec<u8>,
    ring: String,
    last_broadcast: Instant,
}

impl OutputAccumulator {
    fn new() -> Self {
        Self {
            full_log: Vec::new(),
            ring: String::new(),
            last_broadcast: Instant::now(),
        }
    }

    fn ingest(
        &mut self,
        bytes: &[u8],
        snapshot: &Arc<Mutex<BackgroundTaskRecord>>,
        promoted: &Arc<AtomicBool>,
        storage: &Arc<StorageHandle>,
        events_tx: &broadcast::Sender<EngineEvent>,
    ) {
        if self.full_log.len() < MAX_LOG_FILE_BYTES {
            let avail = MAX_LOG_FILE_BYTES.saturating_sub(self.full_log.len());
            let take = bytes.len().min(avail);
            if let Some(chunk) = bytes.get(..take) {
                self.full_log.extend_from_slice(chunk);
            }
        }
        self.ring.push_str(&String::from_utf8_lossy(bytes));
        if self.ring.len() > MAX_TAIL_BYTES {
            self.ring = tail_utf8(&self.ring, MAX_TAIL_BYTES);
        }
        if promoted.load(Ordering::Relaxed) && self.last_broadcast.elapsed() >= PROGRESS_THROTTLE {
            self.last_broadcast = Instant::now();
            let updated = {
                let mut rec = lock_or_recover(snapshot, "bg_task_progress");
                rec.output_tail.clone_from(&self.ring);
                rec.clone()
            };
            note_write(
                "bg_task_progress",
                storage.upsert_background_task(updated.clone()),
            );
            emit(
                events_tx,
                EngineEvent::BackgroundTaskUpdated { task: updated },
            );
        }
    }
}

async fn spill_overflow_log(full_log: Vec<u8>, promoted: bool, log_path: &Path) -> Option<String> {
    if full_log.len() <= MAX_TAIL_BYTES || !promoted {
        return None;
    }
    let path_owned = log_path.to_path_buf();
    let written = crate::off_worker::blocking(move || {
        bistre_protocol::atomic_write_bytes(&path_owned, &full_log)
            .map_err(|_| BistreError::new(DiagnosticKey::StorageIoError))?;
        Ok(path_owned.to_string_lossy().into_owned())
    })
    .await;
    match written {
        Ok(p) => Some(p),
        Err(err) => {
            tracing::debug!(key = err.key.as_key(), "overflow log spill skipped");
            None
        }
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

async fn pump_pipe<R: tokio::io::AsyncRead + Unpin>(
    mut reader: Option<R>,
    tx: mpsc::Sender<Vec<u8>>,
) {
    let Some(ref mut pipe) = reader else {
        return;
    };
    let mut buf = [0_u8; 4096];
    let mut total = 0_usize;
    while total < MAX_LOG_FILE_BYTES {
        match pipe.read(&mut buf).await {
            Ok(0) | Err(_) => break,
            Ok(n) => {
                total = total.saturating_add(n);
                let Some(slice) = buf.get(..n) else {
                    break;
                };
                if tx.send(slice.to_vec()).await.is_err() {
                    break;
                }
            }
        }
    }
}

fn tail_utf8(text: &str, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text.to_owned();
    }
    let start = text.ceil_char_boundary(text.len().saturating_sub(max_bytes));
    text.get(start..).unwrap_or_default().to_owned()
}

fn compact_label(command: &str) -> String {
    let single = command.split_whitespace().collect::<Vec<_>>().join(" ");
    let mut label: String = single.chars().take(64).collect();
    if single.chars().count() > 64 {
        label.push_str("...");
    }
    label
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
