//! Type-erased `StorageHandle` write dispatch onto the single-writer SQLite actor.

use std::path::Path;
use std::sync::atomic::Ordering;
use std::sync::{Arc, mpsc};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};
use rusqlite::Connection;

use crate::durability::{StorageErrorKind, classify_storage_error, reopen_writer};
use crate::query_util::{ErasedValue, downcast_erased, run_tx_mut_erased, writer_downcast_error};
use crate::writer::WriteTask;
use crate::{StorageHandle, thread_repo};

type ConnSlotOp = Box<dyn FnOnce(&mut Option<Connection>) -> BistreResult<ErasedValue> + Send>;
pub(crate) type ConnWriteOp = Box<dyn FnOnce(&mut Connection) -> BistreResult<ErasedValue> + Send>;

impl StorageHandle {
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
        self.writer
            .enqueue_blocking(task, &self.db_path, &self.read_pool)?;
        #[cfg(test)]
        self.shared.enqueued_writes.fetch_add(1, Ordering::Release);
        match reply_rx.recv() {
            Ok(outcome) => outcome,
            Err(_) => Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized)),
        }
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
        self.try_write_queued_with(label, || f)
    }

    /// Enqueues a lazily constructed write closure onto the single-writer actor without blocking.
    /// `make_op` runs only after confirming the writer queue has capacity, so callers retain
    /// ownership of any payload when the queue is full.
    pub(crate) fn try_write_queued_with<F>(
        &self,
        label: &'static str,
        make_op: impl FnOnce() -> F,
    ) -> BistreResult<bool>
    where
        F: FnOnce(&mut Connection) -> BistreResult<()> + Send + 'static,
    {
        if self.shared.writer_poisoned.load(Ordering::Acquire) {
            return Err(writer_poisoned_error());
        }
        if self.shared.shutting_down.load(Ordering::Acquire) {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        }
        if crate::fail_point_hit!("wal_queue_full") {
            return Ok(false);
        }
        let db_path = Arc::clone(&self.db_path);
        self.writer.try_enqueue_with(
            move || {
                let f = make_op();
                Box::new(move |slot_res| {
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
                })
            },
            &self.db_path,
            &self.read_pool,
        )
    }
}

fn maybe_reopen_writer(conn: &mut Connection, err: &BistreError, db_path: &Path) {
    if classify_storage_error(err) == StorageErrorKind::StorageIoError {
        reopen_writer(conn, db_path);
    }
}

pub(crate) fn writer_poisoned_error() -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageIoError, "storage_writer_poisoned")
}
