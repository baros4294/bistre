//! Deferred trigram FTS5 forensic scrub, durable `kv_meta` pending flag, and coalesced
//! single-writer actor dispatch (`D4-05`, `A-121`).

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use rusqlite::Connection;

use crate::boot_snapshot::{delete_kv_meta_on, get_kv_meta_on, set_kv_meta_on};
use crate::durability::{finalize_forensic_delete, fts_table_exists, map_sqlite_err};
use crate::maintenance::post_boot::{clear_clean_shutdown_on, mark_clean_shutdown_on};
use crate::read_pool::ReadPool;
use crate::schema::run_reclaim_storage;
use crate::{StorageHandle, WriterMessage};

/// `kv_meta` key recording that deleted rows require a deferred trigram scrub + WAL truncate.
pub(crate) const KV_FORENSIC_SCRUB_PENDING_KEY: &str = "storage.forensic_scrub_pending";

/// Idle coalescing window before a background forensic scrub runs after the last node delete.
pub(crate) const FORENSIC_SCRUB_COALESCE_DELAY: Duration = Duration::from_millis(75);

/// Records a durable pending-scrub flag in `kv_meta` inside a delete transaction.
pub(crate) fn mark_forensic_scrub_pending(conn: &Connection) -> BistreResult<()> {
    set_kv_meta_on(conn, KV_FORENSIC_SCRUB_PENDING_KEY, "1")
}

/// Returns whether a deferred forensic scrub is pending in `kv_meta`.
pub(crate) fn is_forensic_scrub_pending(conn: &Connection) -> BistreResult<bool> {
    Ok(get_kv_meta_on(conn, KV_FORENSIC_SCRUB_PENDING_KEY)?.as_deref() == Some("1"))
}

/// Clears the pending forensic-scrub flag in `kv_meta`.
pub(crate) fn clear_forensic_scrub_pending(conn: &Connection) -> BistreResult<()> {
    delete_kv_meta_on(conn, KV_FORENSIC_SCRUB_PENDING_KEY)
}

/// Scrubs FTS5 shadow tables (`nodes_fts_tri`, and `nodes_fts` when `secure-delete = 1` was not
/// enabled on it) by running `optimize` (falling back to `rebuild`), unless the index is stale.
pub(crate) fn scrub_fts5_for_forensic_delete(
    conn: &Connection,
    fts_word_secure_delete: bool,
) -> BistreResult<()> {
    if get_kv_meta_on(conn, "search.fts_stale")?.as_deref() == Some("1") {
        return Ok(());
    }
    let tables: &[&str] = if fts_word_secure_delete {
        &["nodes_fts_tri"]
    } else {
        &["nodes_fts", "nodes_fts_cjk", "nodes_fts_tri"]
    };
    for table in tables {
        if !fts_table_exists(conn, table)? {
            continue;
        }
        let opt_sql = format!("INSERT INTO {table}({table}) VALUES('optimize')");
        let reb_sql = format!("INSERT INTO {table}({table}) VALUES('rebuild')");
        if conn.execute(&opt_sql, []).is_err() {
            conn.execute(&reb_sql, []).map_err(map_sqlite_err)?;
        }
    }
    Ok(())
}

/// Completes any pending deferred forensic scrub: runs FTS5 `optimize` without holding
/// `ReadPool::quiesce`, clears the pending flag, acquires `ReadPool::quiesce` strictly around
/// `finalize_forensic_delete` (`wal_checkpoint(TRUNCATE)` + `.pre-v*.bak` pruning), and re-warms
/// idle readers.
pub(crate) fn run_pending_forensic_scrub_with_quiesce(
    conn: &Connection,
    db_path: &Path,
    fts_word_secure_delete: bool,
    read_pool: Option<&ReadPool>,
    has_pre_migration_backups: Option<&AtomicBool>,
) -> BistreResult<bool> {
    if !is_forensic_scrub_pending(conn)? {
        return Ok(false);
    }
    scrub_fts5_for_forensic_delete(conn, fts_word_secure_delete)?;
    clear_forensic_scrub_pending(conn)?;
    let quiesce = read_pool.map(ReadPool::quiesce);
    let finalize_res =
        finalize_forensic_delete(conn, db_path, read_pool, has_pre_migration_backups);
    drop(quiesce);
    if finalize_res.is_err()
        && let Err(mark_err) = mark_forensic_scrub_pending(conn)
    {
        tracing::warn!(
            key = mark_err.key.as_key(),
            "failed to re-mark pending forensic scrub after checkpoint error"
        );
    }
    if let Some(pool) = read_pool {
        pool.rewarm();
    }
    finalize_res?;
    Ok(true)
}

const WRITER_QUEUE_CAP: usize = 256;

/// Startup flags passed into [`run_writer_loop`].
pub(crate) struct WriterLoopFlags {
    pub(crate) fts_secure_delete: Arc<AtomicBool>,
    pub(crate) clean_shutdown_active: bool,
}

/// Spawns the dedicated single-writer actor thread and returns its bounded sender and join handle.
pub(crate) fn spawn_writer_thread(
    writer_conn: Connection,
    db_path: PathBuf,
    read_pool: ReadPool,
    scrub_deadline: Arc<Mutex<Option<Instant>>>,
    has_pre_migration_backups: Arc<AtomicBool>,
    loop_flags: WriterLoopFlags,
) -> BistreResult<(mpsc::SyncSender<WriterMessage>, JoinHandle<()>)> {
    let (writer_tx, writer_rx) = mpsc::sync_channel::<WriterMessage>(WRITER_QUEUE_CAP);
    let handle = thread::Builder::new()
        .name("bistre-sqlite-writer".to_owned())
        .spawn(move || {
            run_writer_loop(
                writer_conn,
                &writer_rx,
                &db_path,
                &read_pool,
                &scrub_deadline,
                &has_pre_migration_backups,
                loop_flags,
            );
        })
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "spawn_writer_thread")
        })?;
    Ok((writer_tx, handle))
}

/// Dedicated single-writer actor loop with coalesced idle forensic-scrub dispatch.
#[expect(
    clippy::too_many_arguments,
    reason = "Single-writer actor receives explicit borrowed synchronization handles without heap boxing."
)]
pub(crate) fn run_writer_loop(
    writer_conn: Connection,
    writer_rx: &mpsc::Receiver<WriterMessage>,
    db_path: &Path,
    read_pool: &ReadPool,
    scrub_deadline: &Mutex<Option<Instant>>,
    has_pre_migration_backups: &AtomicBool,
    flags: WriterLoopFlags,
) {
    let mut writer_conn = Some(writer_conn);
    let fts_secure_delete = flags.fts_secure_delete;
    let mut clean_shutdown_active = flags.clean_shutdown_active;
    loop {
        let wait = next_scrub_wait(scrub_deadline);
        let msg = match wait {
            None => match writer_rx.recv() {
                Ok(m) => m,
                Err(_) => break,
            },
            Some(Duration::ZERO) => {
                if let Some(conn) = writer_conn.as_ref()
                    && let Err(err) = run_pending_forensic_scrub_with_quiesce(
                        conn,
                        db_path,
                        fts_secure_delete.load(Ordering::Acquire),
                        Some(read_pool),
                        Some(has_pre_migration_backups),
                    )
                {
                    tracing::warn!(key = err.key.as_key(), "background forensic scrub failed");
                }
                continue;
            }
            Some(timeout) => match writer_rx.recv_timeout(timeout) {
                Ok(m) => m,
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            },
        };
        match msg {
            WriterMessage::Execute(task) => {
                if clean_shutdown_active && let Some(conn) = writer_conn.as_ref() {
                    match clear_clean_shutdown_on(conn) {
                        Ok(()) => clean_shutdown_active = false,
                        Err(err) => tracing::warn!(
                            key = err.key.as_key(),
                            "could not clear storage.clean_shutdown on first write"
                        ),
                    }
                }
                task(&mut writer_conn);
            }
            WriterMessage::Shutdown { reply, mark_clean } => {
                *lock_or_recover(scrub_deadline, "forensic_scrub_deadline") = None;
                let res = match writer_conn.as_ref() {
                    Some(conn) => {
                        if let Err(err) = run_pending_forensic_scrub_with_quiesce(
                            conn,
                            db_path,
                            fts_secure_delete.load(Ordering::Acquire),
                            None,
                            Some(has_pre_migration_backups),
                        ) {
                            tracing::warn!(
                                key = err.key.as_key(),
                                "pending forensic scrub during shutdown failed"
                            );
                        }
                        let marker_res = match (mark_clean, clean_shutdown_active) {
                            (true, _) => mark_clean_shutdown_on(conn),
                            (false, true) => clear_clean_shutdown_on(conn),
                            (false, false) => Ok(()),
                        };
                        if let Err(err) = marker_res {
                            tracing::warn!(
                                key = err.key.as_key(),
                                mark_clean,
                                "clean_shutdown update failed"
                            );
                        }
                        run_reclaim_storage(conn)
                    }
                    None => Err(crate::writer_poisoned_error()),
                };
                if reply.send(res).is_err() {
                    tracing::debug!("shutdown caller stopped waiting for the checkpoint");
                }
                break;
            }
        }
    }
}

pub(crate) fn next_scrub_wait(scrub_deadline: &Mutex<Option<Instant>>) -> Option<Duration> {
    let mut guard = lock_or_recover(scrub_deadline, "forensic_scrub_deadline");
    let deadline = (*guard)?;
    let now = Instant::now();
    if now >= deadline {
        *guard = None;
        Some(Duration::ZERO)
    } else {
        Some(deadline.saturating_duration_since(now))
    }
}

/// Marks a pending forensic scrub when node rows were removed and commits the transaction.
pub(crate) fn commit_node_delete_tx(
    tx: rusqlite::Transaction<'_>,
    removed_nodes: bool,
) -> BistreResult<bool> {
    if removed_nodes {
        mark_forensic_scrub_pending(&tx)?;
    }
    tx.commit().map_err(map_sqlite_err)?;
    Ok(removed_nodes)
}

impl StorageHandle {
    /// Executes a closure with direct access to the writer's `Option<Connection>` slot,
    /// failing closed and poisoning the writer if the slot is left as `None`.
    pub(crate) fn write_conn_slot<T, F>(&self, f: F) -> BistreResult<T>
    where
        T: Send + 'static,
        F: FnOnce(&mut Option<Connection>) -> BistreResult<T> + Send + 'static,
    {
        if self.writer_poisoned.load(Ordering::Acquire) {
            return Err(crate::writer_poisoned_error());
        }
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        let writer_poisoned = Arc::clone(&self.writer_poisoned);
        let task: crate::WriteTask = Box::new(move |conn_slot| {
            let outcome = if conn_slot.is_none() {
                Err(crate::writer_poisoned_error())
            } else {
                let res = f(conn_slot);
                if conn_slot.is_none() {
                    writer_poisoned.store(true, Ordering::Release);
                }
                res
            };
            if reply_tx.send(outcome).is_err() {
                tracing::debug!("storage caller stopped waiting for the write result");
            }
        });
        self.writer_tx
            .send(WriterMessage::Execute(task))
            .map_err(|_| BistreError::new(DiagnosticKey::RuntimeNotInitialized))?;
        reply_rx
            .recv()
            .map_err(|_| BistreError::new(DiagnosticKey::InternalError))?
    }

    /// Schedules a coalesced background forensic-finalization task on the writer actor via
    /// `try_write_queued` so rapid back-to-back deletes share a single trigram scrub + WAL truncate.
    pub(crate) fn schedule_forensic_scrub(&self) {
        let was_armed = {
            let mut guard =
                lock_or_recover(&self.forensic_scrub_deadline, "forensic_scrub_deadline");
            let armed = guard.is_some();
            *guard = Some(Instant::now() + FORENSIC_SCRUB_COALESCE_DELAY);
            armed
        };
        if was_armed {
            return;
        }
        if let Err(err) = self.try_write_queued("forensic_scrub_arm", |_| Ok(())) {
            tracing::warn!(
                key = err.key.as_key(),
                "could not wake writer for background forensic scrub"
            );
        }
    }

    pub(crate) fn finish_node_delete(&self, removed_nodes: bool) {
        if removed_nodes {
            self.schedule_forensic_scrub();
        }
    }

    /// Synchronously completes any pending deferred forensic scrub (trigram FTS5 optimize,
    /// narrowed read-pool quiesce around `wal_checkpoint(TRUNCATE)` and `.pre-v*.bak` pruning,
    /// and reader re-warming).
    pub fn flush_forensic_scrub(&self) -> BistreResult<()> {
        let db_path = self.db_path.clone();
        let read_pool = self.read_pool.clone();
        let fts_secure_delete = self.fts_secure_delete.load(Ordering::Acquire);
        let deadline = Arc::clone(&self.forensic_scrub_deadline);
        let has_pre_mig = Arc::clone(&self.has_pre_migration_backups);
        self.write(move |conn| {
            *lock_or_recover(&deadline, "forensic_scrub_deadline") = None;
            run_pending_forensic_scrub_with_quiesce(
                conn,
                &db_path,
                fts_secure_delete,
                Some(&read_pool),
                Some(&has_pre_mig),
            )
            .map(|_| ())
        })
    }
}
