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
use crate::writer_worker::spawn_writer_thread;

#[path = "writer_lifecycle.rs"]
mod lifecycle;

pub(crate) type WriteTask = Box<dyn FnOnce(BistreResult<&mut Option<Connection>>) + Send + 'static>;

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

    pub(crate) fn try_enqueue_with(
        self: &Arc<Self>,
        make_task: impl FnOnce() -> WriteTask,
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
        self.push_task_locked(&mut state, make_task(), db_path, read_pool)?;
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
