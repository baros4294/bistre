//! Dedicated single-writer SQLite actor thread, type-erased write dispatch,
//! transaction wrappers, and clean shutdown lifecycle.

use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::{Arc, mpsc};
use std::thread::JoinHandle;

use bistre_protocol::{BistreError, BistreResult, CheckpointStats, DiagnosticKey, lock_or_recover};
use rusqlite::Connection;

use crate::durability::{StorageErrorKind, classify_storage_error, reopen_writer};
use crate::query_util::{ErasedValue, downcast_erased, run_tx_mut_erased, writer_downcast_error};
use crate::read_pool::ReadPool;
use crate::{StorageHandle, boot_snapshot, durability, thread_repo};

pub(crate) type WriteTask = Box<dyn FnOnce(BistreResult<&mut Option<Connection>>) + Send + 'static>;
type ConnSlotOp = Box<dyn FnOnce(&mut Option<Connection>) -> BistreResult<ErasedValue> + Send>;
pub(crate) type ConnWriteOp = Box<dyn FnOnce(&mut Connection) -> BistreResult<ErasedValue> + Send>;

const WRITER_QUEUE_CAPACITY: usize = 256;

pub(crate) enum WriterMessage {
    Execute(WriteTask),
    ShrinkMemory {
        reply: mpsc::SyncSender<BistreResult<()>>,
    },
    #[cfg(any(test, feature = "test-support"))]
    InspectDeferredOpen {
        reply: mpsc::SyncSender<bool>,
    },
    Shutdown {
        mark_clean: bool,
        reply: mpsc::SyncSender<BistreResult<CheckpointStats>>,
    },
}

#[derive(Debug)]
pub(crate) enum WriterLifecycle {
    Pending {
        conn: Option<Connection>,
        boot_state: boot_snapshot::WriterBootState,
        baseline_meta: (u64, bool),
    },
    Running {
        tx: mpsc::SyncSender<WriterMessage>,
        handle: JoinHandle<()>,
    },
    Stopped,
}

pub(crate) fn shutdown_writer_conn(
    conn: &Connection,
    db_path: &Path,
    read_pool: &ReadPool,
    has_written: bool,
    mark_clean: bool,
    baseline_meta: (u64, bool),
) -> BistreResult<CheckpointStats> {
    let stats = if !has_written && durability::wal_is_absent_or_empty(db_path) {
        CheckpointStats {
            busy: 0,
            log_frames: 0,
            checkpointed_frames: 0,
        }
    } else {
        durability::checkpoint_truncate_checked_with_pool(conn, 8, Some(read_pool))?
    };
    if mark_clean {
        let (fts_stale, latest_cursor) = if has_written {
            boot_snapshot::load_boot_readonly_meta(conn)?
        } else {
            (baseline_meta.1, baseline_meta.0)
        };
        durability::write_clean_shutdown_sentinel(db_path, latest_cursor, fts_stale)?;
    } else {
        durability::remove_clean_shutdown_sentinel(db_path);
    }
    Ok(stats)
}

pub(crate) fn shutdown_unopened_writer(
    db_path: &Path,
    read_pool: &ReadPool,
    has_written: bool,
    mark_clean: bool,
    baseline_meta: (u64, bool),
) -> BistreResult<CheckpointStats> {
    if durability::wal_is_absent_or_empty(db_path) && (!has_written || !mark_clean) {
        if mark_clean {
            durability::write_clean_shutdown_sentinel(db_path, baseline_meta.0, baseline_meta.1)?;
        } else {
            durability::remove_clean_shutdown_sentinel(db_path);
        }
        return Ok(CheckpointStats {
            busy: 0,
            log_frames: 0,
            checkpointed_frames: 0,
        });
    }
    let conn = durability::open_configured_writer_clean(db_path)?;
    shutdown_writer_conn(
        &conn,
        db_path,
        read_pool,
        has_written,
        mark_clean,
        baseline_meta,
    )
}

fn shrink_and_evict_writer(
    slot: &mut Option<Connection>,
    db_path: &Path,
    deferred_open: &mut bool,
    deferred_pragmas: &mut bool,
) -> BistreResult<()> {
    let Some(conn) = slot.as_ref() else {
        return if *deferred_open {
            Ok(())
        } else {
            Err(writer_poisoned_error())
        };
    };
    if !durability::wal_is_absent_or_empty(db_path) {
        conn.query_row("PRAGMA wal_checkpoint(PASSIVE)", [], |_| Ok(()))
            .map_err(durability::map_sqlite_err)?;
    }
    conn.flush_prepared_statement_cache();
    durability::exec_batch(conn, "PRAGMA shrink_memory;")?;
    drop(slot.take());
    *deferred_open = true;
    *deferred_pragmas = true;
    Ok(())
}

fn execute_writer_task(
    task: WriteTask,
    slot: &mut Option<Connection>,
    db_path: &Path,
    deferred_open: &mut bool,
    deferred_pragmas: &mut bool,
    has_written: &mut bool,
) {
    if *deferred_open {
        match durability::open_configured_writer_clean(db_path) {
            Ok(c) => {
                *slot = Some(c);
                *deferred_open = false;
            }
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "deferred writer open failed");
                task(Err(err));
                return;
            }
        }
    }
    if *deferred_pragmas && let Some(c) = slot.as_ref() {
        match durability::apply_deferred_writer_pragmas(c) {
            Ok(()) => *deferred_pragmas = false,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "deferred writer pragma setup failed"
                );
                task(Err(err));
                return;
            }
        }
    }
    *has_written = true;
    task(Ok(slot));
}

fn spawn_writer_thread(
    conn: Option<Connection>,
    db_path: Arc<Path>,
    read_pool: ReadPool,
    boot_state: boot_snapshot::WriterBootState,
    baseline_meta: (u64, bool),
) -> BistreResult<(mpsc::SyncSender<WriterMessage>, JoinHandle<()>)> {
    let (tx, rx) = mpsc::sync_channel::<WriterMessage>(WRITER_QUEUE_CAPACITY);
    let mut thread_builder = std::thread::Builder::new().name("bistre-sqlite-writer".to_owned());
    if cfg!(target_os = "android") {
        thread_builder = thread_builder.stack_size(512 * 1024);
    }
    let handle = thread_builder
        .spawn(move || {
            let mut slot = conn;
            let mut deferred_open = slot.is_none();
            let mut has_written = boot_state == boot_snapshot::WriterBootState::DirtyReady;
            let mut deferred_pragmas = boot_state == boot_snapshot::WriterBootState::CleanDeferred;
            while let Ok(msg) = rx.recv() {
                match msg {
                    WriterMessage::Execute(task) => execute_writer_task(
                        task,
                        &mut slot,
                        &db_path,
                        &mut deferred_open,
                        &mut deferred_pragmas,
                        &mut has_written,
                    ),
                    WriterMessage::ShrinkMemory { reply } => {
                        let outcome = shrink_and_evict_writer(
                            &mut slot,
                            &db_path,
                            &mut deferred_open,
                            &mut deferred_pragmas,
                        );
                        if reply.send(outcome).is_err() {
                            tracing::debug!("storage shrink_memory reply receiver dropped");
                        }
                    }
                    #[cfg(any(test, feature = "test-support"))]
                    WriterMessage::InspectDeferredOpen { reply } => {
                        if reply.send(deferred_open && slot.is_none()).is_err() {
                            tracing::debug!("storage inspect reply receiver dropped");
                        }
                    }
                    WriterMessage::Shutdown { mark_clean, reply } => {
                        let stats = match slot.as_ref() {
                            Some(c) => shutdown_writer_conn(
                                c,
                                &db_path,
                                &read_pool,
                                has_written,
                                mark_clean,
                                baseline_meta,
                            ),
                            None if deferred_open => shutdown_unopened_writer(
                                &db_path,
                                &read_pool,
                                has_written,
                                mark_clean,
                                baseline_meta,
                            ),
                            None => Err(writer_poisoned_error()),
                        };
                        drop(slot.take());
                        if reply.send(stats).is_err() {
                            tracing::debug!("storage shutdown reply receiver dropped");
                        }
                        break;
                    }
                }
            }
        })
        .map_err(|_| BistreError::with_detail(DiagnosticKey::InternalError, "spawn_writer"))?;
    Ok((tx, handle))
}

impl StorageHandle {
    pub(crate) fn ensure_writer_tx(&self) -> BistreResult<mpsc::SyncSender<WriterMessage>> {
        let mut guard = lock_or_recover(&self.writer, "writer");
        match &*guard {
            WriterLifecycle::Running { tx, .. } => return Ok(tx.clone()),
            WriterLifecycle::Stopped => {
                return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
            }
            WriterLifecycle::Pending { .. } => {}
        }
        let WriterLifecycle::Pending {
            conn,
            boot_state,
            baseline_meta,
        } = std::mem::replace(&mut *guard, WriterLifecycle::Stopped)
        else {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        };
        let (tx, handle) = spawn_writer_thread(
            conn,
            Arc::clone(&self.db_path),
            self.read_pool.clone(),
            boot_state,
            baseline_meta,
        )?;
        let cloned = tx.clone();
        *guard = WriterLifecycle::Running { tx, handle };
        Ok(cloned)
    }

    pub(crate) fn running_writer_tx(&self) -> Option<mpsc::SyncSender<WriterMessage>> {
        let guard = lock_or_recover(&self.writer, "writer");
        match &*guard {
            WriterLifecycle::Running { tx, .. } => Some(tx.clone()),
            WriterLifecycle::Pending { .. } | WriterLifecycle::Stopped => None,
        }
    }

    /// Executes `f` with direct mutable access to the writer connection slot.
    pub(crate) fn write_conn_slot<T: Send + 'static>(
        &self,
        f: impl FnOnce(&mut Option<Connection>) -> BistreResult<T> + Send + 'static,
    ) -> BistreResult<T> {
        let raw = self
            .write_conn_slot_erased(Box::new(move |slot| Ok(Box::new(f(slot)?) as ErasedValue)))?;
        downcast_erased(raw)
    }

    fn write_conn_slot_erased(&self, f: ConnSlotOp) -> BistreResult<ErasedValue> {
        if self.shared.writer_poisoned.load(Ordering::Acquire) {
            return Err(writer_poisoned_error());
        }
        if self.shared.shutting_down.load(Ordering::Acquire) {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        }
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        let shared = Arc::clone(&self.shared);
        let task: WriteTask = Box::new(move |slot_res| {
            let outcome = match slot_res {
                Ok(slot) => {
                    let outcome = f(slot);
                    if slot.is_none() {
                        shared.writer_poisoned.store(true, Ordering::Release);
                    }
                    outcome
                }
                Err(err) => Err(err),
            };
            if reply_tx.send(outcome).is_err() {
                tracing::debug!("storage write reply receiver dropped");
            }
        });
        self.ensure_writer_tx()?
            .send(WriterMessage::Execute(task))
            .map_err(|_| BistreError::new(DiagnosticKey::RuntimeNotInitialized))?;
        #[cfg(test)]
        self.shared.enqueued_writes.fetch_add(1, Ordering::Release);
        reply_rx
            .recv()
            .unwrap_or_else(|_| Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized)))
    }

    /// Executes `f` inside an `IMMEDIATE` transaction on the single-writer actor thread.
    pub(crate) fn write_tx<T: Send + 'static>(
        &self,
        f: impl FnOnce(&rusqlite::Transaction<'_>) -> BistreResult<T> + Send + 'static,
    ) -> BistreResult<T> {
        let mut f = Some(f);
        let raw = self.write_erased(Box::new(move |conn| {
            run_tx_mut_erased(conn, &mut |tx| {
                let op = f.take().ok_or_else(writer_downcast_error)?;
                Ok(Box::new(op(tx)?) as ErasedValue)
            })
        }))?;
        downcast_erased(raw)
    }

    pub(crate) fn write_exec<P: rusqlite::Params + Send + 'static>(
        &self,
        sql: &'static str,
        p: P,
    ) -> BistreResult<usize> {
        self.write(move |conn| thread_repo::exec_cached(conn, sql, p))
    }

    /// Executes a synchronous write closure on the single-writer actor thread.
    pub(crate) fn write<
        T: Send + 'static,
        F: FnOnce(&mut Connection) -> BistreResult<T> + Send + 'static,
    >(
        &self,
        f: F,
    ) -> BistreResult<T> {
        let raw = self.write_erased(Box::new(move |conn| Ok(Box::new(f(conn)?) as ErasedValue)))?;
        downcast_erased(raw)
    }

    pub(crate) fn write_erased(&self, f: ConnWriteOp) -> BistreResult<ErasedValue> {
        let db_path = Arc::clone(&self.db_path);
        let shared = Arc::clone(&self.shared);
        self.write_conn_slot_erased(Box::new(move |conn_slot| {
            let conn = conn_slot.as_mut().ok_or_else(writer_poisoned_error)?;
            let outcome = f(conn);
            if outcome.is_ok() {
                shared.write_commits.fetch_add(1, Ordering::Release);
            } else if let Err(err) = &outcome {
                maybe_reopen_writer(conn, err, &db_path);
            }
            outcome
        }))
    }

    /// Enqueues a write closure onto the single-writer actor without blocking the caller.
    pub(crate) fn try_write_queued(
        &self,
        label: &'static str,
        f: impl FnOnce(&mut Connection) -> BistreResult<()> + Send + 'static,
    ) -> BistreResult<bool> {
        if self.shared.writer_poisoned.load(Ordering::Acquire) {
            return Err(writer_poisoned_error());
        }
        if self.shared.shutting_down.load(Ordering::Acquire) {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        }
        let db_path = Arc::clone(&self.db_path);
        let task: WriteTask = Box::new(move |slot_res| {
            let conn_slot = match slot_res {
                Ok(slot) => slot,
                Err(err) => {
                    tracing::warn!(
                        op = label,
                        key = err.key.as_key(),
                        "dropping queued sqlite write after deferred pragma setup failed"
                    );
                    return;
                }
            };
            let Some(conn) = conn_slot.as_mut() else {
                tracing::warn!(
                    op = label,
                    "dropping queued sqlite write on poisoned writer"
                );
                return;
            };
            if let Err(err) = f(conn) {
                maybe_reopen_writer(conn, &err, &db_path);
                tracing::warn!(
                    op = label,
                    key = err.key.as_key(),
                    "queued sqlite write failed"
                );
            }
        });
        if crate::fail_point_hit!("wal_queue_full") {
            return Ok(false);
        }
        match self
            .ensure_writer_tx()?
            .try_send(WriterMessage::Execute(task))
        {
            Ok(()) => Ok(true),
            Err(mpsc::TrySendError::Full(_)) => Ok(false),
            Err(mpsc::TrySendError::Disconnected(_)) => {
                Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized))
            }
        }
    }
}

pub(crate) fn send_shutdown(
    tx: &mpsc::SyncSender<WriterMessage>,
    mark_clean: bool,
) -> mpsc::Receiver<BistreResult<CheckpointStats>> {
    let (reply, reply_rx) = mpsc::sync_channel(1);
    if tx
        .send(WriterMessage::Shutdown { mark_clean, reply })
        .is_err()
    {
        tracing::debug!("storage writer already stopped");
    }
    reply_rx
}

fn maybe_reopen_writer(conn: &mut Connection, err: &BistreError, db_path: &Path) {
    if classify_storage_error(err) == StorageErrorKind::StorageIoError {
        reopen_writer(conn, db_path);
    }
}

pub(crate) fn writer_poisoned_error() -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageIoError, "storage_writer_poisoned")
}

/// Joins the single-writer thread; a panic there is reported, never swallowed.
pub(crate) fn join_writer(handle: JoinHandle<()>) {
    if handle.join().is_err() {
        tracing::error!("storage writer thread panicked");
    }
}
