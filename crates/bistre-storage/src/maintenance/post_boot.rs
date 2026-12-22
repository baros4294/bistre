//! Clean-shutdown fast path, unclean `PRAGMA quick_check(1)` recovery, and one-shot
//! deferred post-boot maintenance (`cleanup_orphaned_logs` + read-only `verify_db_integrity`).

use std::fmt;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Condvar, Mutex, PoisonError, mpsc};
use std::thread::{self, JoinHandle};
use std::time::Duration;

use bistre_protocol::{
    BistreError, BistreResult, CursorEventRecord, DiagnosticKey, EngineEvent, lock_or_recover,
};
use rusqlite::Connection;

use crate::boot_snapshot::{delete_kv_meta_on, get_kv_meta_on, set_kv_meta_on};
use crate::durability::{
    STORAGE_DETAIL_CORRUPT, StorageErrorKind, append_os_suffix, map_sqlite_err,
    open_readonly_connection, verify_db_integrity,
};
use crate::harness_recovery::EventReplayRing;
use crate::maintenance::backup::cleanup_orphaned_logs;
use crate::maintenance::fts_repair::{
    FTS_REPAIR_COALESCE_DELAY, FtsRepairContext, verify_fts5_read_only,
};
use crate::{StorageHandle, WriterMessage, now_unix_ms};

pub(crate) const KV_CLEAN_SHUTDOWN_KEY: &str = "storage.clean_shutdown";
pub(crate) const KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY: &str = "storage.last_full_integrity_check_ms";
pub(crate) const PERIODIC_INTEGRITY_CHECK_INTERVAL_MS: i64 = 7 * 24 * 60 * 60 * 1_000;
pub(crate) const POST_BOOT_SETTLE_DELAY: Duration = Duration::from_millis(150);

/// Callback invoked if deferred background integrity verification detects corruption.
pub type IntegrityFaultListener = Arc<dyn Fn(&BistreError) + Send + Sync>;

/// Records which startup integrity path [`StorageHandle::open`] took.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartupIntegrityMode {
    FullMigrationCheck,
    CleanFastPath,
    UncleanQuickCheck,
}

pub(crate) struct StartupCheckOutcome {
    pub(crate) mode: StartupIntegrityMode,
    pub(crate) integrity_verified: bool,
    pub(crate) need_deferred_integrity: bool,
    pub(crate) clean_shutdown_active: bool,
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
enum PostBootSignal {
    Waiting,
    RunNow,
    Cancelled,
}

#[derive(Clone, Copy)]
struct PostBootChecks {
    deferred_integrity: bool,
    fts_check: bool,
}

struct IntegrityShared {
    verified: AtomicBool,
    fault: Mutex<Option<BistreError>>,
    listener: Mutex<Option<IntegrityFaultListener>>,
    event_ring: Arc<EventReplayRing>,
    latest_cursor: Arc<AtomicU64>,
}

impl IntegrityShared {
    fn finish_verify(&self, res: BistreResult<()>) -> BistreResult<()> {
        match res {
            Ok(()) => {
                self.verified.store(true, Ordering::Release);
                Ok(())
            }
            Err(err) => {
                self.record_fault(&err);
                Err(err)
            }
        }
    }

    fn record_fault(&self, err: &BistreError) {
        let detail = err
            .detail_code
            .clone()
            .unwrap_or_else(|| STORAGE_DETAIL_CORRUPT.to_owned());
        tracing::error!(kind = ?StorageErrorKind::StorageCorrupt, key = err.key.as_key(), detail = %detail, "deferred storage integrity verification detected corruption");
        *lock_or_recover(&self.fault, "integrity_fault") = Some(err.clone());
        let cursor = self.latest_cursor.fetch_add(1, Ordering::AcqRel) + 1;
        self.event_ring.push(CursorEventRecord {
            cursor,
            thread_id: None,
            event: EngineEvent::DiagnosticRaised {
                key: err.key,
                detail_code: Some(detail),
            },
            created_at_ms: now_unix_ms(),
        });
        if let Some(cb) = lock_or_recover(&self.listener, "integrity_fault_listener").clone() {
            cb(err);
        }
    }
}

/// Cohesive post-boot integrity & maintenance state owned by [`StorageHandle`].
pub(crate) struct PostBootState {
    mode: StartupIntegrityMode,
    shared: Arc<IntegrityShared>,
    signal: Arc<(Mutex<PostBootSignal>, Condvar)>,
    thread: Mutex<Option<JoinHandle<()>>>,
}

impl fmt::Debug for PostBootState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PostBootState")
            .field("mode", &self.mode)
            .field("verified", &self.shared.verified.load(Ordering::Relaxed))
            .finish_non_exhaustive()
    }
}

pub(crate) fn is_wal_absent_or_empty(db_path: &Path) -> bool {
    match std::fs::metadata(append_os_suffix(db_path, "-wal")) {
        Ok(meta) => meta.len() == 0,
        Err(err) => err.kind() == std::io::ErrorKind::NotFound,
    }
}

pub(crate) fn mark_clean_shutdown_on(conn: &Connection) -> BistreResult<()> {
    set_kv_meta_on(conn, KV_CLEAN_SHUTDOWN_KEY, "1")
}

pub(crate) fn clear_clean_shutdown_on(conn: &Connection) -> BistreResult<()> {
    delete_kv_meta_on(conn, KV_CLEAN_SHUTDOWN_KEY)
}

pub(crate) fn record_full_integrity_verified_on(
    conn: &Connection,
    now_ms: i64,
) -> BistreResult<()> {
    set_kv_meta_on(
        conn,
        KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY,
        &now_ms.to_string(),
    )
}

fn verify_db_quick_check(conn: &Connection) -> BistreResult<()> {
    let status: String = conn
        .query_row("PRAGMA quick_check(1)", [], |r| r.get(0))
        .map_err(map_sqlite_err)?;
    if !status.eq_ignore_ascii_case("ok") {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            format!("{STORAGE_DETAIL_CORRUPT}_quick_check"),
        ));
    }
    Ok(())
}

fn verify_clean_file_size(conn: &Connection, db_path: &Path) -> BistreResult<()> {
    let pages: i64 = conn
        .pragma_query_value(None, "page_count", |r| r.get(0))
        .map_err(map_sqlite_err)?;
    let psize: i64 = conn
        .pragma_query_value(None, "page_size", |r| r.get(0))
        .map_err(map_sqlite_err)?;
    let expected = u64::try_from(pages)
        .unwrap_or(0)
        .saturating_mul(u64::try_from(psize).unwrap_or(0));
    let actual = std::fs::metadata(db_path)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::StorageIoError, "stat_db_file"))?
        .len();
    if expected == 0 || actual < expected {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            format!("{STORAGE_DETAIL_CORRUPT}_truncated"),
        ));
    }
    Ok(())
}

pub(crate) fn evaluate_startup_integrity(
    conn: &Connection,
    db_path: &Path,
    migrated: bool,
    wal_clean_before_open: bool,
) -> BistreResult<StartupCheckOutcome> {
    if migrated {
        clear_clean_shutdown_on(conn)?;
        record_full_integrity_verified_on(conn, now_unix_ms())?;
        return Ok(StartupCheckOutcome {
            mode: StartupIntegrityMode::FullMigrationCheck,
            integrity_verified: true,
            need_deferred_integrity: false,
            clean_shutdown_active: false,
        });
    }
    let has_clean_marker = get_kv_meta_on(conn, KV_CLEAN_SHUTDOWN_KEY)?.as_deref() == Some("1");
    let last_check_ms =
        get_kv_meta_on(conn, KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY)?.and_then(|raw| {
            match raw.parse::<i64>() {
                Ok(ts) => Some(ts),
                Err(err) => {
                    tracing::debug!(error = %err, "ignoring invalid last_full_integrity_check_ms");
                    None
                }
            }
        });
    if has_clean_marker && wal_clean_before_open {
        verify_clean_file_size(conn, db_path)?;
        let due = last_check_ms.is_none_or(|ts| {
            now_unix_ms().saturating_sub(ts) >= PERIODIC_INTEGRITY_CHECK_INTERVAL_MS
        });
        return Ok(StartupCheckOutcome {
            mode: StartupIntegrityMode::CleanFastPath,
            integrity_verified: false,
            need_deferred_integrity: due,
            clean_shutdown_active: true,
        });
    }
    verify_db_quick_check(conn)?;
    Ok(StartupCheckOutcome {
        mode: StartupIntegrityMode::UncleanQuickCheck,
        integrity_verified: false,
        need_deferred_integrity: true,
        clean_shutdown_active: has_clean_marker,
    })
}

impl PostBootState {
    pub(crate) fn spawn(
        db_path: PathBuf,
        outcome: &StartupCheckOutcome,
        writer_tx: mpsc::SyncSender<WriterMessage>,
        event_ring: Arc<EventReplayRing>,
        latest_cursor: Arc<AtomicU64>,
        fts_repair: FtsRepairContext,
    ) -> Self {
        let shared = Arc::new(IntegrityShared {
            verified: AtomicBool::new(outcome.integrity_verified),
            fault: Mutex::new(None),
            listener: Mutex::new(None),
            event_ring,
            latest_cursor,
        });
        let signal = Arc::new((Mutex::new(PostBootSignal::Waiting), Condvar::new()));
        let (worker_signal, worker_shared, checks) = (
            Arc::clone(&signal),
            Arc::clone(&shared),
            PostBootChecks {
                deferred_integrity: outcome.need_deferred_integrity,
                fts_check: outcome.mode != StartupIntegrityMode::FullMigrationCheck,
            },
        );
        let thread = match thread::Builder::new()
            .name("bistre-sqlite-post-boot".to_owned())
            .spawn(move || {
                run_post_boot_pass(
                    &worker_signal,
                    &db_path,
                    checks,
                    &writer_tx,
                    &worker_shared,
                    &fts_repair,
                );
            }) {
            Ok(handle) => Some(handle),
            Err(err) => {
                tracing::warn!(error = %err, "could not spawn post-boot maintenance thread");
                None
            }
        };
        Self {
            mode: outcome.mode,
            shared,
            signal,
            thread: Mutex::new(thread),
        }
    }

    pub(crate) fn is_verified(&self) -> bool {
        self.shared.verified.load(Ordering::Acquire)
    }

    pub(crate) fn cancel_and_join(&self) {
        self.transition_and_join(PostBootSignal::Cancelled);
    }

    fn transition_and_join(&self, next: PostBootSignal) {
        {
            let mut state = lock_or_recover(&self.signal.0, "post_boot_signal");
            if *state != PostBootSignal::Cancelled {
                *state = next;
                self.signal.1.notify_all();
            }
        }
        let mut guard = lock_or_recover(&self.thread, "post_boot_thread");
        if let Some(handle) = guard.take()
            && handle.join().is_err()
        {
            tracing::error!("post-boot maintenance thread panicked");
        }
    }
}

fn is_cancelled(signal: &(Mutex<PostBootSignal>, Condvar)) -> bool {
    *lock_or_recover(&signal.0, "post_boot_signal") == PostBootSignal::Cancelled
}

fn run_post_boot_pass(
    signal: &(Mutex<PostBootSignal>, Condvar),
    db_path: &Path,
    checks: PostBootChecks,
    writer_tx: &mpsc::SyncSender<WriterMessage>,
    shared: &IntegrityShared,
    fts_repair: &FtsRepairContext,
) {
    {
        let state = lock_or_recover(&signal.0, "post_boot_signal");
        let (state, _) = signal
            .1
            .wait_timeout_while(state, POST_BOOT_SETTLE_DELAY, |s| {
                *s == PostBootSignal::Waiting
            })
            .unwrap_or_else(PoisonError::into_inner);
        if *state == PostBootSignal::Cancelled {
            return;
        }
    }
    let has_task_logs = db_path.parent().is_some_and(|dir| {
        std::fs::symlink_metadata(dir.join("task_logs")).is_ok_and(|m| m.is_dir())
    });
    if !has_task_logs && !checks.deferred_integrity && !checks.fts_check {
        return;
    }
    if is_cancelled(signal) {
        return;
    }
    let Ok(ro_conn) = open_readonly_connection(db_path).inspect_err(|err| {
        tracing::warn!(
            key = err.key.as_key(),
            "post-boot maintenance could not open read-only connection"
        );
    }) else {
        return;
    };
    if is_cancelled(signal) {
        return;
    }
    if has_task_logs {
        cleanup_orphaned_logs(&ro_conn, db_path);
    }
    if checks.fts_check {
        run_post_boot_fts_verification(&ro_conn, writer_tx, fts_repair, signal);
    }
    if !checks.deferred_integrity || is_cancelled(signal) {
        drop(ro_conn);
        return;
    }
    let res = verify_db_integrity(&ro_conn, db_path);
    drop(ro_conn);
    if shared.finish_verify(res).is_ok() && !is_cancelled(signal) {
        persist_last_full_check_async(writer_tx, now_unix_ms());
    }
}

fn run_post_boot_fts_verification(
    ro_conn: &Connection,
    writer_tx: &mpsc::SyncSender<WriterMessage>,
    fts_repair: &FtsRepairContext,
    signal: &(Mutex<PostBootSignal>, Condvar),
) {
    if is_cancelled(signal) || fts_repair.fts_stale.load(Ordering::Acquire) {
        return;
    }
    let fts_res = verify_fts5_read_only(ro_conn).and_then(|()| {
        if is_cancelled(signal) {
            return Ok(());
        }
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        if writer_tx
            .try_send(WriterMessage::VerifyFts5Integrity { reply: reply_tx })
            .is_err()
        {
            return Ok(());
        }
        match reply_rx.recv_timeout(Duration::from_secs(2)) {
            Ok(res) => res,
            Err(err) => {
                tracing::debug!(error = %err, "timed out waiting for FTS5 integrity-check");
                Ok(())
            }
        }
    });
    if let Err(err) = fts_res {
        tracing::warn!(
            key = err.key.as_key(),
            detail = ?err.detail_code,
            "post-boot FTS5 verification detected drift or corruption; scheduling background repair"
        );
        fts_repair.fts_stale.store(true, Ordering::Release);
        if !is_cancelled(signal) {
            persist_fts_stale_async(writer_tx);
            if fts_repair.arm_repair(FTS_REPAIR_COALESCE_DELAY)
                && writer_tx.try_send(WriterMessage::Wake).is_err()
            {
                tracing::debug!("could not wake writer for post-boot FTS5 repair");
            }
        }
    }
}

fn persist_fts_stale_async(writer_tx: &mpsc::SyncSender<WriterMessage>) {
    let (reply_tx, reply_rx) = mpsc::sync_channel(1);
    let task: crate::WriteTask = Box::new(move |conn_slot| {
        let res = match conn_slot.as_ref() {
            Some(conn) => set_kv_meta_on(conn, "search.fts_stale", "1").inspect_err(|err| {
                tracing::warn!(
                    key = err.key.as_key(),
                    "could not persist search.fts_stale during post-boot check"
                );
            }),
            None => Err(crate::writer_poisoned_error()),
        };
        if reply_tx.send(res).is_err() {
            tracing::debug!("post-boot fts_stale caller stopped waiting");
        }
    });
    if writer_tx.try_send(WriterMessage::Execute(task)).is_ok()
        && let Err(err) = reply_rx.recv_timeout(Duration::from_secs(2))
    {
        tracing::debug!(error = %err, "timed out waiting for search.fts_stale write");
    }
}

fn persist_last_full_check_async(writer_tx: &mpsc::SyncSender<WriterMessage>, now_ms: i64) {
    let (reply_tx, reply_rx) = mpsc::sync_channel(1);
    let task: crate::WriteTask = Box::new(move |conn_slot| {
        let res = match conn_slot.as_ref() {
            Some(conn) => record_full_integrity_verified_on(conn, now_ms).inspect_err(|err| {
                tracing::warn!(
                    key = err.key.as_key(),
                    "could not persist storage.last_full_integrity_check_ms"
                );
            }),
            None => Err(crate::writer_poisoned_error()),
        };
        if reply_tx.send(res).is_err() {
            tracing::debug!("post-boot timestamp caller stopped waiting");
        }
    });
    if writer_tx.try_send(WriterMessage::Execute(task)).is_ok()
        && let Err(err) = reply_rx.recv_timeout(Duration::from_secs(2))
    {
        tracing::debug!(error = %err, "timed out waiting for integrity timestamp write");
    }
}

impl StorageHandle {
    #[must_use]
    pub fn startup_integrity_mode(&self) -> StartupIntegrityMode {
        self.post_boot.mode
    }

    #[must_use]
    pub fn background_integrity_fault(&self) -> Option<BistreError> {
        lock_or_recover(&self.post_boot.shared.fault, "integrity_fault").clone()
    }

    pub fn set_integrity_fault_listener(&self, listener: IntegrityFaultListener) {
        let existing = {
            let mut slot =
                lock_or_recover(&self.post_boot.shared.listener, "integrity_fault_listener");
            let existing = lock_or_recover(&self.post_boot.shared.fault, "integrity_fault").clone();
            let invoke = existing.as_ref().map(|_| Arc::clone(&listener));
            *slot = Some(listener);
            existing.zip(invoke)
        };
        if let Some((err, cb)) = existing {
            cb(&err);
        }
    }

    pub fn verify_integrity_now(&self) -> BistreResult<()> {
        let res = {
            let ro_conn = self.open_reader()?;
            verify_db_integrity(&ro_conn, &self.db_path)
        };
        self.post_boot.shared.finish_verify(res)?;
        let now_ms = now_unix_ms();
        if let Err(err) = self.write(move |conn| record_full_integrity_verified_on(conn, now_ms)) {
            tracing::warn!(
                key = err.key.as_key(),
                "could not persist storage.last_full_integrity_check_ms after explicit check"
            );
        }
        Ok(())
    }

    pub fn flush_post_boot_maintenance(&self) {
        self.post_boot.transition_and_join(PostBootSignal::RunNow);
    }
}
