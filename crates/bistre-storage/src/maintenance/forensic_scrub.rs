//! Deferred trigram FTS5 forensic scrub, durable `kv_meta` pending flag, and coalesced
//! single-writer actor dispatch (`D4-05`).

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::{self, JoinHandle};
use std::time::{Duration, Instant};

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, lock_or_recover};
use rusqlite::Connection;

use crate::boot_snapshot::{delete_kv_meta_on, get_kv_meta_on, set_kv_meta_on};
use crate::durability::{
    FtsSecureDeleteStatus, enable_fts5_secure_delete, finalize_forensic_delete, fts_table_exists,
    map_sqlite_err,
};
use crate::maintenance::clean_boot::{self, WriterSlot};
use crate::maintenance::fts_repair::{
    FTS_REPAIR_COALESCE_DELAY, FTS5_MANIFEST, FtsRepairContext, compute_repair_backoff,
    verify_fts5_integrity_commands,
};
use crate::maintenance::post_boot::{clear_clean_shutdown_on, mark_clean_shutdown_on};
use crate::read_pool::ReadPool;
use crate::schema::run_reclaim_storage;
use crate::{ShutdownReply, StorageHandle, WriterMessage};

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

/// Scrubs every FTS5 table without active `secure-delete = 1` (`nodes_fts_tri`, plus
/// `nodes_fts` and/or `memory_entries_fts` when their `secure-delete` setting is disabled) by
/// running `optimize` (falling back to `rebuild`). Returns `Ok(false)` when FTS5 is already
/// stale so callers keep `storage.forensic_scrub_pending` armed until repair finishes.
pub(crate) fn scrub_fts5_for_forensic_delete(
    conn: &Connection,
    fts_secure_delete: FtsSecureDeleteStatus,
    fts_repair: Option<&FtsRepairContext>,
) -> BistreResult<bool> {
    if get_kv_meta_on(conn, "search.fts_stale")?.as_deref() == Some("1") {
        return Ok(false);
    }
    for entry in &FTS5_MANIFEST {
        let table = entry.table;
        if fts_secure_delete.is_hardened(table) || !fts_table_exists(conn, table)? {
            continue;
        }
        if let Err(opt_raw) = conn.execute(
            &format!("INSERT INTO {table}({table}) VALUES('optimize')"),
            [],
        ) && let Err(reb_raw) = conn.execute(
            &format!("INSERT INTO {table}({table}) VALUES('rebuild')"),
            [],
        ) {
            let (opt_err, reb_err) = (map_sqlite_err(opt_raw), map_sqlite_err(reb_raw));
            if reb_err.key == DiagnosticKey::StorageSearchIndexCorrupt
                || opt_err.key == DiagnosticKey::StorageSearchIndexCorrupt
            {
                if let Err(err) = set_kv_meta_on(conn, "search.fts_stale", "1") {
                    tracing::error!(
                        key = err.key.as_key(),
                        "forensic scrub: failed to persist search.fts_stale"
                    );
                }
                if let Some(repair) = fts_repair {
                    let _armed = repair.mark_stale_and_arm();
                }
                return Err(BistreError::new(DiagnosticKey::StorageSearchIndexCorrupt));
            }
            return Err(reb_err);
        }
    }
    Ok(true)
}

/// Completes any pending deferred forensic scrub: runs FTS5 `optimize` without holding
/// `ReadPool::quiesce`, clears the pending flag (only when FTS5 is not stale), acquires
/// `ReadPool::quiesce` strictly around `finalize_forensic_delete` (`wal_checkpoint(TRUNCATE)` +
/// `.pre-v*.bak` pruning), and re-warms idle readers.
pub(crate) fn run_pending_forensic_scrub_with_quiesce(
    conn: &Connection,
    db_path: &Path,
    fts_secure_delete: FtsSecureDeleteStatus,
    fts_repair: Option<&FtsRepairContext>,
    read_pool: Option<&ReadPool>,
    has_pre_migration_backups: Option<&AtomicBool>,
) -> BistreResult<bool> {
    if get_kv_meta_on(conn, KV_FORENSIC_SCRUB_PENDING_KEY)?.as_deref() != Some("1") {
        return Ok(false);
    }
    if !scrub_fts5_for_forensic_delete(conn, fts_secure_delete, fts_repair)? {
        return Ok(false);
    }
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
#[derive(Clone)]
pub(crate) struct WriterLoopFlags {
    pub(crate) fts_repair: FtsRepairContext,
    pub(crate) clean_shutdown_active: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WriterTimerEvent {
    ForensicScrub,
    FtsRepair,
}

/// Spawns the dedicated single-writer actor thread and returns its bounded sender and join handle.
pub(crate) fn spawn_writer_thread(
    writer_slot: WriterSlot,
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
                writer_slot,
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

pub(crate) fn run_online_fts_repair(
    conn: &mut Connection,
    fts_repair: &FtsRepairContext,
    scrub_deadline: &Mutex<Option<Instant>>,
    repair_attempts: &mut u32,
) {
    if !crate::search::rebuild_stale_search_index(conn) {
        match enable_fts5_secure_delete(conn) {
            Ok(status) => {
                fts_repair.set_secure_delete_status(status);
                if let Err(err) = crate::boot_snapshot::record_bootstrap_version_on(conn, status) {
                    tracing::warn!(key = err.key.as_key(), "bootstrap_version persist failed");
                }
            }
            Err(err) => {
                tracing::warn!(key = err.key.as_key(), "FTS5 secure-delete re-apply failed");
            }
        }
        fts_repair.fts_stale.store(false, Ordering::Release);
        *repair_attempts = 0;
        match is_forensic_scrub_pending(conn) {
            Ok(true) => {
                lock_or_recover(scrub_deadline, "forensic_scrub_deadline")
                    .get_or_insert_with(|| Instant::now() + FORENSIC_SCRUB_COALESCE_DELAY);
            }
            Ok(false) => {}
            Err(err) => tracing::warn!(
                key = err.key.as_key(),
                "pending forensic scrub check failed"
            ),
        }
        return;
    }
    *repair_attempts = repair_attempts.saturating_add(1);
    if let Some(delay) = compute_repair_backoff(*repair_attempts) {
        fts_repair.schedule_retry(delay);
        tracing::warn!(
            attempt = *repair_attempts,
            delay_ms = delay.as_millis(),
            "online FTS5 repair retry scheduled"
        );
    } else {
        tracing::error!(
            attempts = *repair_attempts,
            "online FTS5 repair exhausted retry limit"
        );
    }
}

fn handle_writer_shutdown(
    slot: &mut WriterSlot,
    db_path: &Path,
    fts_repair: &FtsRepairContext,
    has_pre_migration_backups: &AtomicBool,
    mark_clean: bool,
    clean_shutdown_active: bool,
) -> ShutdownReply {
    if mark_clean && clean_shutdown_active && slot.conn.is_none() && slot.lazy_sync.is_some() {
        let z = crate::CheckpointStats {
            busy: 0,
            log_frames: 0,
            checkpointed_frames: 0,
        };
        return (Ok(z), None);
    }
    if let Err(err) = slot.ensure_open(db_path) {
        return (Err(err), None);
    }
    let Some(conn) = slot.conn.as_ref() else {
        return (Err(crate::writer_poisoned_error()), None);
    };
    if let Err(err) = run_pending_forensic_scrub_with_quiesce(
        conn,
        db_path,
        fts_repair.secure_delete_status(),
        Some(fts_repair),
        None,
        Some(has_pre_migration_backups),
    ) {
        tracing::warn!(
            key = err.key.as_key(),
            "pending forensic scrub during shutdown failed"
        );
    }
    let marker_res = match (mark_clean, clean_shutdown_active) {
        (true, false) => mark_clean_shutdown_on(conn),
        (false, true) => clear_clean_shutdown_on(conn),
        (true, true) | (false, false) => Ok(()),
    };
    if let Err(err) = marker_res {
        tracing::warn!(
            key = err.key.as_key(),
            mark_clean,
            "clean_shutdown update failed"
        );
    }
    let stats = run_reclaim_storage(conn);
    let clean_meta =
        match (mark_clean && stats.is_ok()).then(|| clean_boot::capture_shutdown_snapshot(conn)) {
            Some(Ok(snap)) => Some(snap),
            Some(Err(err)) => {
                tracing::debug!(key = err.key.as_key(), "snapshot failed");
                None
            }
            None => None,
        };
    (stats, clean_meta)
}

fn dispatch_writer_execute(
    slot: &mut WriterSlot,
    db_path: &Path,
    clean_shutdown_active: &mut bool,
    task: crate::WriteTask,
) {
    if let Err(err) = slot.ensure_open(db_path) {
        tracing::warn!(key = err.key.as_key(), "lazy writer open failed");
    }
    if *clean_shutdown_active && let Some(conn) = slot.conn.as_ref() {
        clean_boot::remove_clean_boot_stamp(db_path);
        if let Err(err) = clear_clean_shutdown_on(conn) {
            tracing::warn!(key = err.key.as_key(), "clear clean_shutdown failed");
        } else {
            *clean_shutdown_active = false;
        }
    }
    task(&mut slot.conn);
}

/// Dedicated single-writer actor loop with coalesced idle forensic-scrub and FTS5-repair dispatch.
#[expect(
    clippy::too_many_arguments,
    reason = "Single-writer actor receives explicit borrowed synchronization handles without heap boxing."
)]
pub(crate) fn run_writer_loop(
    mut slot: WriterSlot,
    writer_rx: &mpsc::Receiver<WriterMessage>,
    db_path: &Path,
    read_pool: &ReadPool,
    scrub_deadline: &Mutex<Option<Instant>>,
    has_pre_migration_backups: &AtomicBool,
    flags: WriterLoopFlags,
) {
    let fts_repair = flags.fts_repair;
    let mut clean_shutdown_active = flags.clean_shutdown_active;
    let mut repair_attempts = 0_u32;
    loop {
        let msg = match next_writer_wait(scrub_deadline, &fts_repair.repair_deadline) {
            None => match writer_rx.recv() {
                Ok(m) => m,
                Err(_) => break,
            },
            Some((Duration::ZERO, WriterTimerEvent::ForensicScrub)) => {
                if let Some(conn) = slot.conn.as_ref()
                    && let Err(err) = run_pending_forensic_scrub_with_quiesce(
                        conn,
                        db_path,
                        fts_repair.secure_delete_status(),
                        Some(&fts_repair),
                        Some(read_pool),
                        Some(has_pre_migration_backups),
                    )
                {
                    tracing::warn!(key = err.key.as_key(), "background forensic scrub failed");
                }
                continue;
            }
            Some((Duration::ZERO, WriterTimerEvent::FtsRepair)) => {
                if slot.ensure_open(db_path).is_ok()
                    && let Some(conn) = slot.conn.as_mut()
                {
                    run_online_fts_repair(conn, &fts_repair, scrub_deadline, &mut repair_attempts);
                }
                continue;
            }
            Some((timeout, _)) => match writer_rx.recv_timeout(timeout) {
                Ok(m) => m,
                Err(mpsc::RecvTimeoutError::Timeout) => continue,
                Err(mpsc::RecvTimeoutError::Disconnected) => break,
            },
        };
        match msg {
            WriterMessage::Wake => {}
            WriterMessage::VerifyFts5Integrity { reply } => {
                let res = slot.ensure_open(db_path).and_then(|()| {
                    slot.conn.as_ref().map_or_else(
                        || Err(crate::writer_poisoned_error()),
                        verify_fts5_integrity_commands,
                    )
                });
                if reply.send(res).is_err() {
                    tracing::debug!("FTS5 integrity caller stopped waiting");
                }
            }
            WriterMessage::Execute(task) => {
                dispatch_writer_execute(&mut slot, db_path, &mut clean_shutdown_active, task);
            }
            WriterMessage::Shutdown { reply, mark_clean } => {
                *lock_or_recover(scrub_deadline, "forensic_scrub_deadline") = None;
                fts_repair.clear_deadline();
                let res = handle_writer_shutdown(
                    &mut slot,
                    db_path,
                    &fts_repair,
                    has_pre_migration_backups,
                    mark_clean,
                    clean_shutdown_active,
                );
                if reply.send(res).is_err() {
                    tracing::debug!("shutdown caller stopped waiting for the checkpoint");
                }
                break;
            }
        }
    }
}

#[cfg(test)]
pub(crate) fn next_scrub_wait(scrub_deadline: &Mutex<Option<Instant>>) -> Option<Duration> {
    let empty = Mutex::new(None);
    next_writer_wait(scrub_deadline, &empty).map(|(wait, _)| wait)
}

pub(crate) fn next_writer_wait(
    scrub_deadline: &Mutex<Option<Instant>>,
    repair_deadline: &Mutex<Option<Instant>>,
) -> Option<(Duration, WriterTimerEvent)> {
    let now = Instant::now();
    let mut scrub = lock_or_recover(scrub_deadline, "forensic_scrub_deadline");
    let mut repair = lock_or_recover(repair_deadline, "fts_repair_deadline");
    let (chosen, event) = match (*scrub, *repair) {
        (Some(s), Some(r)) if r <= s => (r, WriterTimerEvent::FtsRepair),
        (Some(s), _) => (s, WriterTimerEvent::ForensicScrub),
        (None, Some(r)) => (r, WriterTimerEvent::FtsRepair),
        (None, None) => return None,
    };
    if now >= chosen {
        match event {
            WriterTimerEvent::ForensicScrub => *scrub = None,
            WriterTimerEvent::FtsRepair => *repair = None,
        }
        Some((Duration::ZERO, event))
    } else {
        Some((chosen.saturating_duration_since(now), event))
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

    /// Arms the coalesced background FTS5 repair timer and wakes the single-writer actor.
    pub(crate) fn schedule_fts_repair(&self) {
        if self.fts_repair.arm_repair(FTS_REPAIR_COALESCE_DELAY)
            && self.writer_tx.try_send(WriterMessage::Wake).is_err()
        {
            tracing::debug!("could not wake writer for background FTS5 repair");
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
        let fts_repair = self.fts_repair.clone();
        let deadline = Arc::clone(&self.forensic_scrub_deadline);
        let has_pre_mig = Arc::clone(&self.has_pre_migration_backups);
        self.write(move |conn| {
            *lock_or_recover(&deadline, "forensic_scrub_deadline") = None;
            run_pending_forensic_scrub_with_quiesce(
                conn,
                &db_path,
                fts_repair.secure_delete_status(),
                Some(&fts_repair),
                Some(&read_pool),
                Some(&has_pre_mig),
            )
            .map(|_| ())
        })
    }
}
