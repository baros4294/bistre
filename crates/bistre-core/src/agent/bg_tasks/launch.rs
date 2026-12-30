//! Desktop-host task launch, live registration, and synchronous-wait promotion handoff.

use std::{
    num::NonZeroU64,
    path::Path,
    sync::{Arc, Mutex, atomic::AtomicBool},
    time::{Duration, Instant},
};

use bistre_protocol::{
    BackgroundTaskRecord, BackgroundTaskStatus, BistreError, BistreResult, DiagnosticKey,
    lock_or_recover,
};
use tokio::{
    io::AsyncWriteExt as _,
    sync::{mpsc, oneshot, watch},
};
use uuid::Uuid;

#[cfg(test)]
use super::supervisor::persist_and_emit;
use super::{
    BackgroundTaskManager, LiveTaskEntry, MAX_ACTIVE_TASKS_PER_THREAD, MAX_SHELL_WAIT_MS,
    STDIN_QUEUE_CAP, ShellLaunchMode,
    launch_guard::{LaunchDropGuard, SyncTaskKillGuard, persist_initial_and_emit_async},
    lifecycle::{TaskLifecycleEvent, TaskLifecycleMachine},
    supervisor::{SupervisorContext, spawn_task_supervisor},
};
use crate::{
    agent::bg_task_io::{compact_label, format_background_handle_output, format_sync_shell_output},
    process_util::{
        ChildContainment, ContainedChild, ContainedStdin, ContainedStdioConfig,
        spawn_contained_with_stdio,
    },
    providers::{AtomicStopSignal, until_cancelled},
    tools::ToolExecutionOutput,
    turn_context::utc_now_unix_ms,
};

struct RegistrationHandles {
    snapshot: Arc<Mutex<BackgroundTaskRecord>>,
    promoted: Arc<AtomicBool>,
    thread_epoch: u64,
    kill_rx: oneshot::Receiver<()>,
    done_tx: watch::Sender<bool>,
    done_rx: watch::Receiver<bool>,
    initial_persist: Option<BackgroundTaskRecord>,
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable run context, command, launch mode, and cancel signal."
)]
pub(super) async fn run_or_background_shell_impl(
    manager: &BackgroundTaskManager,
    root_path: &Path,
    thread_id: &str,
    run_id: &str,
    command: &str,
    label: Option<&str>,
    launch_mode: ShellLaunchMode,
    cancel_flag: &Arc<AtomicStopSignal>,
) -> BistreResult<ToolExecutionOutput> {
    ensure_thread_task_capacity(manager, thread_id)?;

    let raw_id = Uuid::now_v7().simple().to_string();
    let task_id = format!("task_{}", raw_id.get(..12).unwrap_or(&raw_id));
    let clean_label = label
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map_or_else(|| compact_label(command), ToOwned::to_owned);
    let started_at_ms = utc_now_unix_ms();
    let started = Instant::now();
    let is_daemon = launch_mode.is_daemon();

    let (mut child, containment) = spawn_piped_shell_child(command, root_path)?;
    let child_stdin = child.stdin.take();
    let child_stdout = child.stdout.take();
    let child_stderr = child.stderr.take();

    let handles = register_live_task(
        manager,
        &task_id,
        thread_id,
        run_id,
        &clean_label,
        command,
        launch_mode,
        started_at_ms,
        child_stdin,
    );
    let aborted = Arc::new(AtomicBool::new(false));
    let persisted = Arc::new(AtomicBool::new(false));
    let launch_guard = LaunchDropGuard {
        manager,
        task_id: &task_id,
        child: Some(child),
        containment: Some(containment),
        aborted: Arc::clone(&aborted),
        persisted: Arc::clone(&persisted),
        armed: true,
    };
    if let Some(record) = handles.initial_persist {
        persist_initial_and_emit_async(manager, record, aborted, persisted).await;
    }
    let Some((child, containment)) = launch_guard.disarm_into_parts() else {
        return Err(BistreError::new(DiagnosticKey::RunInterrupted));
    };

    let (promote_tx, promote_rx) = match launch_mode {
        ShellLaunchMode::ImmediateBackground { .. } => (None, None),
        ShellLaunchMode::SyncThenPromote { .. } => {
            let (tx, rx) = oneshot::channel();
            (Some(tx), Some(rx))
        }
    };

    let sup_ctx = build_supervisor_context(
        manager,
        task_id.clone(),
        thread_id.to_owned(),
        handles.thread_epoch,
        is_daemon,
        started,
        Arc::clone(&handles.snapshot),
        Arc::clone(&handles.promoted),
        handles.done_tx,
    );
    spawn_task_supervisor(
        &manager.supervisors,
        sup_ctx,
        child,
        containment,
        child_stdout,
        child_stderr,
        handles.kill_rx,
        promote_rx,
    );

    if let (ShellLaunchMode::SyncThenPromote { wait_ms }, Some(promote_tx)) =
        (launch_mode, promote_tx)
        && let Some(sync_out) = wait_for_sync_window(
            manager,
            &task_id,
            &clean_label,
            wait_ms,
            started,
            cancel_flag,
            &handles.snapshot,
            handles.done_rx,
            promote_tx,
        )
        .await?
    {
        return Ok(sync_out);
    }

    let live_tail = lock_or_recover(&handles.snapshot, "bg_task_tail_read")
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

fn ensure_thread_task_capacity(
    manager: &BackgroundTaskManager,
    thread_id: &str,
) -> BistreResult<()> {
    let active = lock_or_recover(&manager.state, "bg_tasks_cap")
        .tasks
        .values()
        .filter(|t| t.thread_id == thread_id)
        .count();
    if active >= MAX_ACTIVE_TASKS_PER_THREAD {
        return Err(crate::tool_spill::err_invalid("bg_task_limit_reached"));
    }
    Ok(())
}

#[expect(
    clippy::too_many_arguments,
    reason = "Registers a live task entry, advances Queued -> Running, and starts stdin pump."
)]
fn register_live_task(
    manager: &BackgroundTaskManager,
    task_id: &str,
    thread_id: &str,
    run_id: &str,
    clean_label: &str,
    command: &str,
    launch_mode: ShellLaunchMode,
    started_at_ms: i64,
    child_stdin: Option<ContainedStdin>,
) -> RegistrationHandles {
    let is_daemon = launch_mode.is_daemon();
    let starts_promoted = launch_mode.starts_promoted();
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
    let promoted = Arc::new(AtomicBool::new(starts_promoted));
    let (kill_tx, kill_rx) = oneshot::channel();
    let (stdin_tx, mut stdin_rx) = mpsc::channel::<Vec<u8>>(STDIN_QUEUE_CAP);
    let (done_tx, done_rx) = watch::channel(false);

    let mut lifecycle = TaskLifecycleMachine::new();
    if let Err(reason) = lifecycle.apply(TaskLifecycleEvent::Start {
        promoted: starts_promoted,
    }) {
        tracing::error!(task_id, reason, "fresh lifecycle failed Queued -> Running");
    }

    let thread_epoch = {
        let mut guard = lock_or_recover(&manager.state, "bg_tasks_insert");
        // Register wakeup notifier and capture epoch before persisting task state or spawning supervisor.
        guard.ensure_notifier(thread_id);
        let epoch = guard.ensure_thread_epoch(thread_id);
        guard.tasks.insert(
            task_id.to_owned(),
            LiveTaskEntry {
                thread_id: thread_id.to_owned(),
                is_daemon,
                lifecycle,
                kill_tx: Some(kill_tx),
                stdin_tx: Some(stdin_tx),
                snapshot: Arc::clone(&snapshot),
            },
        );
        epoch
    };

    if let Some(mut stdin) = child_stdin {
        crate::task_spawn::spawn_erased(async move {
            while let Some(bytes) = stdin_rx.recv().await {
                if stdin.write_all(&bytes).await.is_err() || stdin.flush().await.is_err() {
                    break;
                }
            }
        });
    }

    RegistrationHandles {
        snapshot,
        promoted,
        thread_epoch,
        kill_rx,
        done_tx,
        done_rx,
        initial_persist: starts_promoted.then_some(initial_record),
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Assembles SupervisorContext from live registration handles."
)]
fn build_supervisor_context(
    manager: &BackgroundTaskManager,
    task_id: String,
    thread_id: String,
    thread_epoch: u64,
    is_daemon: bool,
    started: Instant,
    snapshot: Arc<Mutex<BackgroundTaskRecord>>,
    promoted: Arc<AtomicBool>,
    done_tx: watch::Sender<bool>,
) -> SupervisorContext {
    SupervisorContext {
        storage: Arc::clone(&manager.storage),
        events_tx: manager.events_tx.clone(),
        state: Arc::clone(&manager.state),
        task_id,
        thread_id,
        thread_epoch,
        is_daemon,
        started,
        snapshot,
        promoted,
        log_dir: manager.data_dir.join("task_logs"),
        done_tx,
    }
}

#[cfg(test)]
pub(super) fn register_test_supervisor(
    manager: &BackgroundTaskManager,
    task_id: &str,
    thread_id: &str,
    run_id: &str,
    is_daemon: bool,
) -> super::supervisor::DelayedSupervisorHandle {
    let handles = register_live_task(
        manager,
        task_id,
        thread_id,
        run_id,
        "Test task",
        "echo test",
        ShellLaunchMode::ImmediateBackground { is_daemon },
        utc_now_unix_ms(),
        None,
    );
    if let Some(record) = handles.initial_persist {
        persist_and_emit(
            &manager.storage,
            &manager.events_tx,
            "bg_task_upsert",
            record,
        );
    }
    super::supervisor::DelayedSupervisorHandle {
        ctx: build_supervisor_context(
            manager,
            task_id.to_owned(),
            thread_id.to_owned(),
            handles.thread_epoch,
            is_daemon,
            Instant::now(),
            handles.snapshot,
            handles.promoted,
            handles.done_tx,
        ),
        kill_rx: handles.kill_rx,
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Coordinates wait timeout, cancellation, and supervisor promotion handoff."
)]
async fn wait_for_sync_window(
    manager: &BackgroundTaskManager,
    task_id: &str,
    clean_label: &str,
    wait_ms: NonZeroU64,
    started: Instant,
    cancel_flag: &Arc<AtomicStopSignal>,
    snapshot: &Arc<Mutex<BackgroundTaskRecord>>,
    mut done_rx: watch::Receiver<bool>,
    promote_tx: oneshot::Sender<oneshot::Sender<bool>>,
) -> BistreResult<Option<ToolExecutionOutput>> {
    let mut kill_guard = SyncTaskKillGuard {
        manager,
        task_id,
        armed: true,
    };
    let wait_dur = Duration::from_millis(wait_ms.get().min(MAX_SHELL_WAIT_MS));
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

    let (ack_tx, ack_rx) = oneshot::channel();
    let promoted = if promote_tx.send(ack_tx).is_ok() {
        tokio::select! {
            res = ack_rx => matches!(res, Ok(true)),
            () = until_cancelled(cancel_flag) => {
                return Err(BistreError::new(DiagnosticKey::RunInterrupted));
            }
        }
    } else {
        false
    };
    if promoted {
        kill_guard.disarm();
        return Ok(None);
    }

    if await_sync_completion(&mut done_rx, cancel_flag).await {
        kill_guard.disarm();
        let rec = lock_or_recover(snapshot, "bg_task_promote_done").clone();
        return Ok(Some(format_sync_shell_output(rec, clean_label, started)));
    }
    Err(BistreError::new(DiagnosticKey::RunInterrupted))
}

async fn await_sync_completion(
    done_rx: &mut watch::Receiver<bool>,
    cancel_flag: &Arc<AtomicStopSignal>,
) -> bool {
    loop {
        if *done_rx.borrow() {
            return true;
        }
        let changed = tokio::select! {
            res = done_rx.changed() => res,
            () = until_cancelled(cancel_flag) => return false,
        };
        if changed.is_err() {
            return *done_rx.borrow();
        }
    }
}

fn spawn_piped_shell_child(
    command: &str,
    root_path: &Path,
) -> BistreResult<(ContainedChild, ChildContainment)> {
    if crate::tools::secret_paths::shell_command_targets_secret_path(command) {
        return Err(crate::tool_spill::err_tier("tier3_shell_blocked"));
    }
    let (mut cmd, _shell) =
        crate::agent::shell_exec::build_shell_or_direct_command(command, root_path);
    spawn_contained_with_stdio(&mut cmd, ContainedStdioConfig::ALL_PIPED)
        .map_err(|_| crate::tool_spill::err_internal("bg_shell_spawn"))
}
