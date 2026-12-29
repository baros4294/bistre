//! Idle eviction and clean shutdown coordination for `WriterActor`.

use std::path::Path;
use std::sync::mpsc;
use std::thread::JoinHandle;

use bistre_protocol::{BistreError, BistreResult, CheckpointStats, DiagnosticKey};
use rusqlite::Connection;

use crate::boot_snapshot::WriterBootState;
use crate::read_pool::ReadPool;
use crate::writer_worker::{evict_pending_conn, join_writers, shutdown_pending_writer};

use super::{ShutdownRequest, WriterActor, WriterPhase, WriterState, wait_cvar};

type PendingReclaim = (
    Option<(Connection, WriterBootState)>,
    Vec<JoinHandle<()>>,
    BistreResult<()>,
);

struct PendingEvictGuard<'a> {
    actor: &'a WriterActor,
}

impl Drop for PendingEvictGuard<'_> {
    fn drop(&mut self) {
        let mut state = self.actor.lock();
        state.pending_conn_evicting = state.pending_conn_evicting.saturating_sub(1);
        self.actor.state_changed.notify_all();
    }
}

impl WriterActor {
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
        let _guard = PendingEvictGuard { actor: self };
        evict_pending_conn(conn, boot_state, db_path)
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
}
