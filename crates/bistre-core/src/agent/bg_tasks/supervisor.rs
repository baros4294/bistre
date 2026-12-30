//! Desktop-host child supervision, bounded pipe drain, finalization, and drop-safe cleanup.

use std::{
    path::PathBuf,
    sync::{
        Arc, Mutex,
        atomic::{AtomicBool, Ordering},
    },
    time::Instant,
};

use bistre_protocol::{BackgroundTaskRecord, BackgroundTaskStatus, EngineEvent, lock_or_recover};
use bistre_storage::StorageHandle;
use tokio::sync::{broadcast, mpsc, oneshot, watch};

use super::{
    CompletedWakeup, ManagerState, WakeupKind,
    launch_guard::SupervisorDropGuard,
    lifecycle::{TaskLifecycleEvent, TransitionEffect},
};
use crate::{
    agent::bg_task_io::{OutputAccumulator, pump_pipe, spill_overflow_log},
    events::{emit, note_write},
    process_util::{ChildContainment, ContainedChild, ContainedStderr, ContainedStdout},
    turn_context::utc_now_unix_ms,
};

/// Outcome returned by the task supervisor when handling a promotion request.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(super) enum PromotionOutcome {
    /// Supervisor transitioned the task to promoted, persisted `Running`, and emitted the event.
    Promoted,
    /// Child already exited or was cancelled before promotion could be accepted.
    AlreadyFinishing,
}

/// One-shot acknowledgment channel sent from `wait_for_sync_window` to `supervise_child`.
pub(super) type PromoteRequest = oneshot::Sender<PromotionOutcome>;

#[cfg(test)]
pub(super) fn persist_and_emit(
    storage: &StorageHandle,
    events_tx: &broadcast::Sender<EngineEvent>,
    tag: &'static str,
    task: BackgroundTaskRecord,
) {
    if note_write(tag, storage.upsert_background_task(task.clone())) == Some(true) {
        emit(events_tx, EngineEvent::BackgroundTaskUpdated { task });
    }
}

pub(super) async fn persist_and_emit_async(
    storage: &Arc<StorageHandle>,
    events_tx: &broadcast::Sender<EngineEvent>,
    tag: &'static str,
    task: BackgroundTaskRecord,
) {
    let to_persist = task.clone();
    let applied = note_write(
        tag,
        crate::off_worker::off_worker(storage, move |s| s.upsert_background_task(to_persist)).await,
    );
    if applied == Some(true) {
        emit(events_tx, EngineEvent::BackgroundTaskUpdated { task });
    }
}

struct SupervisedResult {
    status: BackgroundTaskStatus,
    exit_code: Option<i32>,
    tail: String,
    overflow_path: Option<String>,
}

pub(super) struct SupervisorContext {
    pub(super) storage: Arc<StorageHandle>,
    pub(super) events_tx: broadcast::Sender<EngineEvent>,
    pub(super) state: Arc<Mutex<ManagerState>>,
    pub(super) task_id: String,
    pub(super) thread_id: String,
    pub(super) thread_epoch: u64,
    pub(super) is_daemon: bool,
    pub(super) started: Instant,
    pub(super) snapshot: Arc<Mutex<BackgroundTaskRecord>>,
    pub(super) promoted: Arc<AtomicBool>,
    pub(super) log_dir: PathBuf,
    pub(super) done_tx: watch::Sender<bool>,
}

#[cfg(test)]
pub(crate) struct DelayedSupervisorHandle {
    pub(super) ctx: SupervisorContext,
    pub(crate) kill_rx: oneshot::Receiver<()>,
}

#[cfg(test)]
impl DelayedSupervisorHandle {
    pub(crate) fn finalize_with(
        self,
        status: BackgroundTaskStatus,
        exit_code: Option<i32>,
        tail: &str,
    ) {
        let finalized = prepare_finalized_task(
            &self.ctx,
            SupervisedResult {
                status,
                exit_code,
                tail: tail.to_owned(),
                overflow_path: None,
            },
            None,
        );
        if finalized.was_promoted {
            persist_and_emit(
                &self.ctx.storage,
                &self.ctx.events_tx,
                "bg_task_upsert_done",
                finalized.final_record,
            );
        }
        finish_finalization(&self.ctx, finalized.notify);
    }

    pub(crate) async fn finalize_with_async(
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
            None,
        )
        .await;
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Tracks child supervisor task in JoinSet with explicit containment, pipe, and promote handles."
)]
pub(super) fn spawn_task_supervisor(
    supervisors: &Mutex<crate::task_spawn::ErasedJoinSet<()>>,
    sup_ctx: SupervisorContext,
    child: ContainedChild,
    containment: ChildContainment,
    child_stdout: Option<ContainedStdout>,
    child_stderr: Option<ContainedStderr>,
    kill_rx: oneshot::Receiver<()>,
    promote_rx: Option<oneshot::Receiver<PromoteRequest>>,
) {
    let mut set = lock_or_recover(supervisors, "bg_task_supervisors");
    while set.try_join_next().is_some() {}
    set.spawn(async move {
        let mut drop_guard = SupervisorDropGuard {
            state: Arc::clone(&sup_ctx.state),
            task_id: sup_ctx.task_id.clone(),
            containment: Some(containment),
            armed: true,
        };
        let result = supervise_child(
            &sup_ctx,
            child,
            &mut drop_guard,
            child_stdout,
            child_stderr,
            kill_rx,
            promote_rx,
        )
        .await;
        finalize_supervised_task(&sup_ctx, result, Some(&mut drop_guard)).await;
    });
}

async fn recv_promote(
    rx: &mut Option<oneshot::Receiver<PromoteRequest>>,
) -> Option<PromoteRequest> {
    match rx {
        Some(ch) => match ch.await {
            Ok(req) => Some(req),
            Err(_) => None,
        },
        None => std::future::pending().await,
    }
}

fn send_promotion_outcome(ack_tx: PromoteRequest, outcome: PromotionOutcome) {
    if ack_tx.send(outcome).is_err() {
        tracing::debug!("sync wait caller dropped before receiving promotion outcome");
    }
}

async fn handle_promotion_request(
    ctx: &SupervisorContext,
    current_tail: &str,
    ack_tx: PromoteRequest,
) {
    let live_rec = {
        let mut guard = lock_or_recover(&ctx.state, "bg_task_promote_handoff");
        let Some(entry) = guard.tasks.get_mut(&ctx.task_id) else {
            send_promotion_outcome(ack_tx, PromotionOutcome::AlreadyFinishing);
            return;
        };
        if let Ok(TransitionEffect::Promoted) = entry.lifecycle.apply(TaskLifecycleEvent::Promote) {
            ctx.promoted.store(true, Ordering::SeqCst);
            let mut snap = lock_or_recover(&ctx.snapshot, "bg_task_promote");
            current_tail.clone_into(&mut snap.output_tail);
            snap.clone()
        } else {
            send_promotion_outcome(ack_tx, PromotionOutcome::AlreadyFinishing);
            return;
        }
    };
    persist_and_emit_async(&ctx.storage, &ctx.events_tx, "bg_task_promote", live_rec).await;
    send_promotion_outcome(ack_tx, PromotionOutcome::Promoted);
}

async fn supervise_child(
    ctx: &SupervisorContext,
    mut child: ContainedChild,
    drop_guard: &mut SupervisorDropGuard,
    stdout: Option<ContainedStdout>,
    stderr: Option<ContainedStderr>,
    mut kill_rx: oneshot::Receiver<()>,
    mut promote_rx: Option<oneshot::Receiver<PromoteRequest>>,
) -> SupervisedResult {
    let (chunk_tx, mut chunk_rx) = mpsc::channel::<Vec<u8>>(64);
    let out_task = crate::task_spawn::spawn_erased(pump_pipe(stdout, chunk_tx.clone()));
    let err_task = crate::task_spawn::spawn_erased(pump_pipe(stderr, chunk_tx));

    let mut output = OutputAccumulator::new();
    let mut killed = false;
    let mut exit_code: Option<i32> = None;
    let mut child_done = false;
    let mut pipes_done = false;

    while !(child_done && pipes_done) {
        tokio::select! {
            _ = &mut kill_rx, if !killed => {
                killed = true;
                drop_guard.kill_tree();
                if let Err(err) = child.kill().await {
                    tracing::debug!(%err, "background child already exited on kill");
                }
            }
            promote_req = recv_promote(&mut promote_rx), if promote_rx.is_some() => {
                promote_rx = None;
                if let Some(ack_tx) = promote_req {
                    handle_promotion_request(ctx, &output.ring, ack_tx).await;
                }
            }
            wait_res = child.wait(), if !child_done => {
                child_done = true;
                match wait_res {
                    Ok(status) => exit_code = status.code(),
                    Err(err) => tracing::warn!(%err, "background child wait failed"),
                }
                record_child_exit(&ctx.state, &ctx.task_id, exit_code);
            }
            maybe_chunk = chunk_rx.recv(), if !pipes_done => {
                match maybe_chunk {
                    Some(bytes) => {
                        if let Some(updated) = output.ingest(&bytes, &ctx.snapshot, &ctx.promoted) {
                            persist_and_emit_async(
                                &ctx.storage,
                                &ctx.events_tx,
                                "bg_task_progress",
                                updated,
                            )
                            .await;
                        }
                    }
                    None => pipes_done = true,
                }
            }
        }
    }
    drop(promote_rx);

    finish_pipes_and_build_result(
        ctx, drop_guard, out_task, err_task, output, killed, exit_code,
    )
    .await
}

async fn finish_pipes_and_build_result(
    ctx: &SupervisorContext,
    drop_guard: &mut SupervisorDropGuard,
    out_task: tokio::task::JoinHandle<()>,
    err_task: tokio::task::JoinHandle<()>,
    output: OutputAccumulator,
    killed: bool,
    exit_code: Option<i32>,
) -> SupervisedResult {
    if let Err(err) = out_task.await {
        tracing::debug!(%err, "stdout pump task ended abnormally");
    }
    if let Err(err) = err_task.await {
        tracing::debug!(%err, "stderr pump task ended abnormally");
    }
    drop_guard.release_containment();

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

fn record_child_exit(state: &Arc<Mutex<ManagerState>>, task_id: &str, exit_code: Option<i32>) {
    let mut guard = lock_or_recover(state, "bg_task_child_exit");
    if let Some(entry) = guard.tasks.get_mut(task_id)
        && let Err(reason) = entry
            .lifecycle
            .apply(TaskLifecycleEvent::ChildExited { exit_code })
    {
        tracing::debug!(task_id, reason, "child exit transition skipped");
    }
}

struct FinalizedTaskState {
    final_record: BackgroundTaskRecord,
    was_promoted: bool,
    notify: Option<Arc<tokio::sync::Notify>>,
}

fn prepare_finalized_task(
    ctx: &SupervisorContext,
    result: SupervisedResult,
    drop_guard: Option<&mut SupervisorDropGuard>,
) -> FinalizedTaskState {
    let finished_at_ms = utc_now_unix_ms();
    let duration_ms = i64::try_from(ctx.started.elapsed().as_millis()).unwrap_or(i64::MAX);

    let mut guard = lock_or_recover(&ctx.state, "bg_task_remove");
    let (status, exit_code, was_promoted) = match guard.tasks.remove(&ctx.task_id) {
        Some(mut entry) => match entry.lifecycle.apply(TaskLifecycleEvent::PipesDrained) {
            Ok(TransitionEffect::Finalized {
                status,
                exit_code,
                promoted,
            }) => (status, exit_code, promoted),
            _ => (
                result.status,
                result.exit_code,
                ctx.promoted.load(Ordering::SeqCst),
            ),
        },
        None => (
            result.status,
            result.exit_code,
            ctx.promoted.load(Ordering::SeqCst),
        ),
    };
    if let Some(drop_guard) = drop_guard {
        drop_guard.disarm();
    }

    let final_record = {
        let mut rec = lock_or_recover(&ctx.snapshot, "bg_task_finalize");
        rec.status = status;
        rec.exit_code = exit_code;
        rec.output_tail = result.tail;
        rec.output_overflow_path = result.overflow_path;
        rec.finished_at_ms = Some(finished_at_ms);
        rec.clone()
    };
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
    FinalizedTaskState {
        final_record,
        was_promoted,
        notify,
    }
}

fn finish_finalization(ctx: &SupervisorContext, notify: Option<Arc<tokio::sync::Notify>>) {
    if ctx.done_tx.send(true).is_err() {
        tracing::debug!(task_id = %ctx.task_id, "sync wait caller already moved to background");
    }
    if let Some(n) = notify {
        n.notify_one();
    }
}

async fn finalize_supervised_task(
    ctx: &SupervisorContext,
    result: SupervisedResult,
    drop_guard: Option<&mut SupervisorDropGuard>,
) {
    let finalized = prepare_finalized_task(ctx, result, drop_guard);
    if finalized.was_promoted {
        persist_and_emit_async(
            &ctx.storage,
            &ctx.events_tx,
            "bg_task_upsert_done",
            finalized.final_record,
        )
        .await;
    }
    finish_finalization(ctx, finalized.notify);
}
