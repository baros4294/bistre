//! Unified single-writer SQLite actor state machine owning the bounded FIFO write queue,
//! lazy writer thread lifecycle, idle eviction, and clean shutdown coordination.

use std::collections::VecDeque;
use std::path::Path;
use std::sync::{Arc, Condvar, Mutex, MutexGuard, PoisonError, mpsc};
use std::thread::JoinHandle;

use bistre_protocol::{BistreError, BistreResult, CheckpointStats, DiagnosticKey, lock_or_recover};
use rusqlite::Connection;

use crate::boot_snapshot::WriterBootState;
use crate::read_pool::ReadPool;
use crate::writer_worker::{
    evict_pending_conn, join_writers, shutdown_pending_writer, spawn_writer_thread,
};

pub(crate) type WriteTask = Box<dyn FnOnce(BistreResult<&mut Option<Connection>>) + Send + 'static>;
type PendingReclaim = (
    Option<(Connection, WriterBootState)>,
    Vec<JoinHandle<()>>,
    BistreResult<()>,
);

const WRITER_QUEUE_CAPACITY: usize = 256;

pub(crate) struct ShutdownRequest {
    pub(crate) mark_clean: bool,
    pub(crate) reply: Option<mpsc::SyncSender<BistreResult<CheckpointStats>>>,
}

enum WriterPhase {
    Pending {
        conn: Option<Connection>,
        boot_state: WriterBootState,
        baseline_meta: (u64, bool),
    },
    Running {
        handle: Option<JoinHandle<()>>,
        deferred_open: bool,
    },
    Stopped,
}

struct WriterState {
    phase: WriterPhase,
    queue: VecDeque<WriteTask>,
    evict_requested: bool,
    evicting: bool,
    evict_gen: u64,
    last_evict_result: Option<BistreResult<()>>,
    pending_conn_evicting: usize,
    stopping: bool,
    shutdown: Option<ShutdownRequest>,
    retired_handles: Vec<JoinHandle<()>>,
}

impl std::fmt::Debug for WriterState {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        f.debug_struct("WriterState")
            .field("queue_len", &self.queue.len())
            .field("evict_requested", &self.evict_requested)
            .field("evicting", &self.evicting)
            .field("stopping", &self.stopping)
            .finish_non_exhaustive()
    }
}

/// Unified single-writer state machine owning the bounded FIFO write queue,
/// lazy writer thread lifecycle, idle connection eviction, and clean shutdown.
#[derive(Debug)]
pub(crate) struct WriterActor {
    state: Mutex<WriterState>,
    not_empty: Condvar,
    not_full: Condvar,
    state_changed: Condvar,
}

pub(crate) enum WorkerAction {
    Execute(WriteTask),
    Evict,
    Shutdown(ShutdownRequest),
}

fn wait_cvar<'a>(
    cvar: &Condvar,
    state: MutexGuard<'a, WriterState>,
) -> MutexGuard<'a, WriterState> {
    cvar.wait(state).unwrap_or_else(PoisonError::into_inner)
}

impl WriterActor {
    pub(crate) fn new_pending(
        conn: Option<Connection>,
        boot_state: WriterBootState,
        baseline_meta: (u64, bool),
    ) -> Arc<Self> {
        Arc::new(Self {
            state: Mutex::new(WriterState {
                phase: WriterPhase::Pending {
                    conn,
                    boot_state,
                    baseline_meta,
                },
                queue: VecDeque::with_capacity(WRITER_QUEUE_CAPACITY.min(32)),
                evict_requested: false,
                evicting: false,
                evict_gen: 0,
                last_evict_result: None,
                pending_conn_evicting: 0,
                stopping: false,
                shutdown: None,
                retired_handles: Vec::new(),
            }),
            not_empty: Condvar::new(),
            not_full: Condvar::new(),
            state_changed: Condvar::new(),
        })
    }

    fn lock(&self) -> MutexGuard<'_, WriterState> {
        lock_or_recover(&self.state, "writer")
    }

    fn ensure_running_locked(
        self: &Arc<Self>,
        state: &mut WriterState,
        db_path: &Arc<Path>,
        read_pool: &ReadPool,
    ) -> BistreResult<()> {
        if matches!(state.phase, WriterPhase::Running { .. }) {
            return Ok(());
        }
        let WriterPhase::Pending {
            conn,
            boot_state,
            baseline_meta,
        } = std::mem::replace(&mut state.phase, WriterPhase::Stopped)
        else {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        };
        let deferred_open = conn.is_none();
        match spawn_writer_thread(
            Arc::clone(self),
            conn,
            Arc::clone(db_path),
            read_pool.clone(),
            boot_state,
            baseline_meta,
        ) {
            Ok(handle) => {
                state.phase = WriterPhase::Running {
                    handle: Some(handle),
                    deferred_open,
                };
                Ok(())
            }
            Err(err) => {
                state.phase = WriterPhase::Pending {
                    conn: None,
                    boot_state,
                    baseline_meta,
                };
                Err(err)
            }
        }
    }

    fn push_task_locked(
        self: &Arc<Self>,
        state: &mut WriterState,
        task: WriteTask,
        db_path: &Arc<Path>,
        read_pool: &ReadPool,
    ) -> BistreResult<()> {
        self.ensure_running_locked(state, db_path, read_pool)?;
        state.queue.push_back(task);
        self.not_empty.notify_one();
        Ok(())
    }

    pub(crate) fn enqueue_blocking(
        self: &Arc<Self>,
        task: WriteTask,
        db_path: &Arc<Path>,
        read_pool: &ReadPool,
    ) -> BistreResult<()> {
        let mut state = self.lock();
        loop {
            if state.stopping || matches!(state.phase, WriterPhase::Stopped) {
                return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
            }
            if state.queue.len() < WRITER_QUEUE_CAPACITY {
                return self.push_task_locked(&mut state, task, db_path, read_pool);
            }
            state = wait_cvar(&self.not_full, state);
        }
    }

    pub(crate) fn try_enqueue(
        self: &Arc<Self>,
        task: WriteTask,
        db_path: &Arc<Path>,
        read_pool: &ReadPool,
    ) -> BistreResult<bool> {
        let mut state = self.lock();
        if state.stopping || matches!(state.phase, WriterPhase::Stopped) {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        }
        if state.queue.len() >= WRITER_QUEUE_CAPACITY {
            return Ok(false);
        }
        self.push_task_locked(&mut state, task, db_path, read_pool)?;
        Ok(true)
    }

    pub(crate) fn set_deferred_open(&self, deferred_open: bool) {
        let mut state = self.lock();
        if let WriterPhase::Running {
            deferred_open: flag,
            ..
        } = &mut state.phase
        {
            *flag = deferred_open;
        }
    }

    pub(crate) fn next_worker_action(&self) -> WorkerAction {
        let mut state = self.lock();
        loop {
            if let Some(task) = state.queue.pop_front() {
                self.not_full.notify_one();
                return WorkerAction::Execute(task);
            }
            if let Some(req) = state.shutdown.take() {
                return WorkerAction::Shutdown(req);
            }
            if state.evict_requested {
                state.evict_requested = false;
                state.evicting = true;
                return WorkerAction::Evict;
            }
            state = wait_cvar(&self.not_empty, state);
        }
    }

    /// Returns `true` when the worker thread should exit to `Pending`.
    pub(crate) fn finish_eviction(
        &self,
        outcome: BistreResult<()>,
        deferred_open: bool,
        has_written: bool,
        baseline_meta: (u64, bool),
    ) -> bool {
        let mut state = self.lock();
        state.evicting = false;
        state.last_evict_result = Some(outcome);
        state.evict_gen = state.evict_gen.wrapping_add(1);
        if state.stopping || !state.queue.is_empty() {
            if let WriterPhase::Running {
                deferred_open: flag,
                ..
            } = &mut state.phase
            {
                *flag = deferred_open;
            }
            self.state_changed.notify_all();
            return false;
        }
        let boot_state = if has_written {
            WriterBootState::DirtyReady
        } else {
            WriterBootState::CleanDeferred
        };
        if let WriterPhase::Running { handle, .. } = std::mem::replace(
            &mut state.phase,
            WriterPhase::Pending {
                conn: None,
                boot_state,
                baseline_meta,
            },
        ) && let Some(h) = handle
        {
            state.retired_handles.push(h);
        }
        self.state_changed.notify_all();
        true
    }

    pub(crate) fn finish_shutdown(&self) {
        let mut state = self.lock();
        if let WriterPhase::Running { handle, .. } =
            std::mem::replace(&mut state.phase, WriterPhase::Stopped)
            && let Some(h) = handle
        {
            state.retired_handles.push(h);
        }
        state.evicting = false;
        state.evict_requested = false;
        state.stopping = true;
        state.evict_gen = state.evict_gen.wrapping_add(1);
        self.not_full.notify_all();
        self.state_changed.notify_all();
    }

    pub(crate) fn reclaim_idle(&self, db_path: &Path) -> BistreResult<()> {
        let (pending, handles, result) = self.begin_reclaim_idle();
        join_writers(handles);
        let Some((conn, boot_state)) = pending else {
            return result;
        };
        let res = evict_pending_conn(conn, boot_state, db_path);
        let mut state = self.lock();
        state.pending_conn_evicting = state.pending_conn_evicting.saturating_sub(1);
        self.state_changed.notify_all();
        res
    }

    fn begin_reclaim_idle(&self) -> PendingReclaim {
        let mut state = self.lock();
        let mut pending = None;
        let mut result = Ok(());
        if !state.stopping {
            match &mut state.phase {
                WriterPhase::Pending {
                    conn, boot_state, ..
                } => {
                    if let Some(taken) = conn.take() {
                        let bs = *boot_state;
                        state.pending_conn_evicting += 1;
                        pending = Some((taken, bs));
                    }
                }
                WriterPhase::Running { .. } => {
                    let target_gen = state.evict_gen.wrapping_add(1);
                    if !state.evicting {
                        state.evict_requested = true;
                        self.not_empty.notify_one();
                    }
                    while state.evict_gen != target_gen
                        && !state.stopping
                        && matches!(state.phase, WriterPhase::Running { .. })
                    {
                        state = wait_cvar(&self.state_changed, state);
                    }
                    if let Some(res) = state.last_evict_result.take() {
                        result = res;
                    }
                }
                WriterPhase::Stopped => {}
            }
        }
        (pending, std::mem::take(&mut state.retired_handles), result)
    }

    fn signal_running_shutdown(
        &self,
        state: &mut WriterState,
        mark_clean: bool,
        reply: Option<mpsc::SyncSender<BistreResult<CheckpointStats>>>,
    ) {
        state.stopping = true;
        state.evict_requested = false;
        state.shutdown = Some(ShutdownRequest { mark_clean, reply });
        self.not_empty.notify_one();
        self.not_full.notify_all();
        self.state_changed.notify_all();
    }

    pub(crate) fn shutdown(
        &self,
        db_path: &Path,
        read_pool: &ReadPool,
        mark_clean: bool,
    ) -> BistreResult<CheckpointStats> {
        let mut state = self.lock();
        while state.pending_conn_evicting > 0 {
            state = wait_cvar(&self.state_changed, state);
        }
        let mut handles = std::mem::take(&mut state.retired_handles);
        if state.stopping || matches!(state.phase, WriterPhase::Stopped) {
            drop(state);
            join_writers(handles);
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        }
        if matches!(state.phase, WriterPhase::Running { .. }) {
            let (reply_tx, reply_rx) = mpsc::sync_channel(1);
            self.signal_running_shutdown(&mut state, mark_clean, Some(reply_tx));
            while !matches!(state.phase, WriterPhase::Stopped) {
                state = wait_cvar(&self.state_changed, state);
            }
            handles.append(&mut state.retired_handles);
            drop(state);
            join_writers(handles);
            return match reply_rx.recv() {
                Ok(checkpoint) => checkpoint,
                Err(_) => Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized)),
            };
        }
        state.stopping = true;
        state.evict_requested = false;
        let prev = std::mem::replace(&mut state.phase, WriterPhase::Stopped);
        self.not_full.notify_all();
        self.state_changed.notify_all();
        drop(state);
        join_writers(handles);
        let WriterPhase::Pending {
            conn,
            boot_state,
            baseline_meta,
        } = prev
        else {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        };
        shutdown_pending_writer(
            conn,
            boot_state,
            baseline_meta,
            db_path,
            read_pool,
            mark_clean,
        )
    }

    pub(crate) fn shutdown_on_drop(&self) {
        let mut state = self.lock();
        let mut handles = std::mem::take(&mut state.retired_handles);
        if matches!(state.phase, WriterPhase::Running { .. }) {
            if !state.stopping {
                self.signal_running_shutdown(&mut state, false, None);
            }
            while !matches!(state.phase, WriterPhase::Stopped) {
                state = wait_cvar(&self.state_changed, state);
            }
            handles.append(&mut state.retired_handles);
        } else {
            state.stopping = true;
            state.phase = WriterPhase::Stopped;
            self.not_full.notify_all();
            self.state_changed.notify_all();
        }
        drop(state);
        join_writers(handles);
    }

    #[cfg(any(test, feature = "test-support"))]
    pub(crate) fn lifecycle_state(&self) -> crate::WriterLifecycleState {
        let state = self.lock();
        match &state.phase {
            WriterPhase::Pending { conn, .. } => crate::WriterLifecycleState::Pending {
                conn_open: conn.is_some(),
            },
            WriterPhase::Running { deferred_open, .. } => crate::WriterLifecycleState::Running {
                deferred_open: *deferred_open,
            },
            WriterPhase::Stopped => crate::WriterLifecycleState::Stopped,
        }
    }

    #[cfg(test)]
    pub(crate) fn is_evict_requested_for_test(&self) -> bool {
        self.lock().evict_requested
    }

    #[cfg(test)]
    pub(crate) fn is_stopping_for_test(&self) -> bool {
        self.lock().stopping
    }
}
