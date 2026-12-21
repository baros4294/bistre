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
use crate::{StorageHandle, WriterMessage, now_unix_ms};

/// `kv_meta` marker persisted during clean [`StorageHandle::shutdown`] prior to WAL truncation.
pub(crate) const KV_CLEAN_SHUTDOWN_KEY: &str = "storage.clean_shutdown";
/// `kv_meta` timestamp (Unix ms) of the last completed full `verify_db_integrity` pass.
pub(crate) const KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY: &str = "storage.last_full_integrity_check_ms";
/// Periodic background deep-integrity verification cadence (7 days).
pub(crate) const PERIODIC_INTEGRITY_CHECK_INTERVAL_MS: i64 = 7 * 24 * 60 * 60 * 1_000;
/// Short one-shot settle delay before running deferred post-boot maintenance (zero polling).
pub(crate) const POST_BOOT_SETTLE_DELAY: Duration = Duration::from_millis(150);

/// Callback invoked if deferred background integrity verification detects corruption.
pub type IntegrityFaultListener = Arc<dyn Fn(&BistreError) + Send + Sync>;

/// Records which startup integrity path [`StorageHandle::open`] took.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum StartupIntegrityMode {
    /// A schema migration ran and executed synchronous full `verify_db_integrity`.
    FullMigrationCheck,
    /// Clean shutdown marker and absent/empty `-wal` allowed O(1) startup validation.
    CleanFastPath,
    /// Unclean shutdown or non-empty `-wal` triggered synchronous `PRAGMA quick_check(1)`.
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

/// Cohesive post-boot integrity & maintenance state owned by [`StorageHandle`].
pub(crate) struct PostBootState {
    mode: StartupIntegrityMode,
    integrity_verified: Arc<AtomicBool>,
    integrity_fault: Arc<Mutex<Option<BistreError>>>,
    fault_listener: Arc<Mutex<Option<IntegrityFaultListener>>>,
    signal: Arc<(Mutex<PostBootSignal>, Condvar)>,
    thread: Mutex<Option<JoinHandle<()>>>,
}

impl fmt::Debug for PostBootState {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("PostBootState")
            .field("mode", &self.mode)
            .field(
                "integrity_verified",
                &self.integrity_verified.load(Ordering::Relaxed),
            )
            .finish_non_exhaustive()
    }
}

/// Returns `true` when `<db_path>-wal` is absent or zero bytes.
pub(crate) fn is_wal_absent_or_empty(db_path: &Path) -> bool {
    let wal_path = append_os_suffix(db_path, "-wal");
    match std::fs::metadata(wal_path) {
        Ok(meta) => meta.len() == 0,
        Err(err) => err.kind() == std::io::ErrorKind::NotFound,
    }
}

/// Persists `storage.clean_shutdown = 1` before final WAL truncation on clean shutdown.
pub(crate) fn mark_clean_shutdown_on(conn: &Connection) -> BistreResult<()> {
    set_kv_meta_on(conn, KV_CLEAN_SHUTDOWN_KEY, "1")
}

/// Clears `storage.clean_shutdown` lazily on the first write transaction after open.
pub(crate) fn clear_clean_shutdown_on(conn: &Connection) -> BistreResult<()> {
    delete_kv_meta_on(conn, KV_CLEAN_SHUTDOWN_KEY)
}

/// Records the timestamp of the latest successful full `verify_db_integrity` pass.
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

/// Runs synchronous `PRAGMA quick_check(1)` to fail closed on B-tree structural corruption.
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

/// O(1) truncation check for clean restarts: verifies the main DB file is at least
/// `page_count * page_size` bytes on disk.
fn verify_clean_file_size(conn: &Connection, db_path: &Path) -> BistreResult<()> {
    let page_count: i64 = conn
        .pragma_query_value(None, "page_count", |r| r.get(0))
        .map_err(map_sqlite_err)?;
    let page_size: i64 = conn
        .pragma_query_value(None, "page_size", |r| r.get(0))
        .map_err(map_sqlite_err)?;
    let expected = u64::try_from(page_count)
        .unwrap_or(0)
        .saturating_mul(u64::try_from(page_size).unwrap_or(0));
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

fn is_periodic_check_due(last_check_ms: Option<i64>, now_ms: i64) -> bool {
    match last_check_ms {
        Some(last_ms) => now_ms.saturating_sub(last_ms) >= PERIODIC_INTEGRITY_CHECK_INTERVAL_MS,
        None => true,
    }
}

/// Evaluates startup integrity after `run_migrations`:
/// - `migrated == true`: full `verify_db_integrity` already ran in `run_tx_migration`.
/// - Clean restart (`storage.clean_shutdown == 1` and absent/empty `-wal`): O(1) validation.
/// - Unclean restart: synchronous `PRAGMA quick_check(1)` + deferred full `verify_db_integrity`.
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
    let last_check_ms = match get_kv_meta_on(conn, KV_LAST_FULL_INTEGRITY_CHECK_MS_KEY)? {
        Some(raw) => match raw.parse::<i64>() {
            Ok(ts) => Some(ts),
            Err(err) => {
                tracing::debug!(error = %err, "ignoring invalid last_full_integrity_check_ms");
                None
            }
        },
        None => None,
    };
    if has_clean_marker && wal_clean_before_open {
        verify_clean_file_size(conn, db_path)?;
        return Ok(StartupCheckOutcome {
            mode: StartupIntegrityMode::CleanFastPath,
            integrity_verified: false,
            need_deferred_integrity: is_periodic_check_due(last_check_ms, now_unix_ms()),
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

struct PostBootWorker {
    db_path: PathBuf,
    need_deferred_integrity: bool,
    writer_tx: mpsc::SyncSender<WriterMessage>,
    integrity_verified: Arc<AtomicBool>,
    integrity_fault: Arc<Mutex<Option<BistreError>>>,
    fault_listener: Arc<Mutex<Option<IntegrityFaultListener>>>,
    event_ring: Arc<EventReplayRing>,
    latest_cursor: Arc<AtomicU64>,
}

impl PostBootState {
    pub(crate) fn spawn(
        db_path: PathBuf,
        outcome: &StartupCheckOutcome,
        writer_tx: mpsc::SyncSender<WriterMessage>,
        event_ring: Arc<EventReplayRing>,
        latest_cursor: Arc<AtomicU64>,
    ) -> Self {
        let integrity_verified = Arc::new(AtomicBool::new(outcome.integrity_verified));
        let integrity_fault = Arc::new(Mutex::new(None));
        let fault_listener = Arc::new(Mutex::new(None));
        let signal = Arc::new((Mutex::new(PostBootSignal::Waiting), Condvar::new()));
        let worker_signal = Arc::clone(&signal);
        let worker = PostBootWorker {
            db_path,
            need_deferred_integrity: outcome.need_deferred_integrity,
            writer_tx,
            integrity_verified: Arc::clone(&integrity_verified),
            integrity_fault: Arc::clone(&integrity_fault),
            fault_listener: Arc::clone(&fault_listener),
            event_ring,
            latest_cursor,
        };
        let thread = match thread::Builder::new()
            .name("bistre-sqlite-post-boot".to_owned())
            .spawn(move || run_post_boot_pass(&worker_signal, &worker))
        {
            Ok(handle) => Some(handle),
            Err(err) => {
                tracing::warn!(error = %err, "could not spawn post-boot maintenance thread");
                None
            }
        };
        Self {
            mode: outcome.mode,
            integrity_verified,
            integrity_fault,
            fault_listener,
            signal,
            thread: Mutex::new(thread),
        }
    }

    pub(crate) fn is_verified(&self) -> bool {
        self.integrity_verified.load(Ordering::Acquire)
    }

    pub(crate) fn cancel_and_join(&self) {
        self.transition_and_join(PostBootSignal::Cancelled);
    }

    fn transition_and_join(&self, next: PostBootSignal) {
        {
            let mut state = lock_or_recover(&self.signal.0, "post_boot_signal");
            if *state == PostBootSignal::Waiting {
                *state = next;
                self.signal.1.notify_all();
            }
        }
        let handle = lock_or_recover(&self.thread, "post_boot_thread").take();
        if let Some(handle) = handle
            && handle.join().is_err()
        {
            tracing::error!("post-boot maintenance thread panicked");
        }
    }
}

fn is_cancelled(signal: &(Mutex<PostBootSignal>, Condvar)) -> bool {
    *lock_or_recover(&signal.0, "post_boot_signal") == PostBootSignal::Cancelled
}

fn run_post_boot_pass(signal: &(Mutex<PostBootSignal>, Condvar), worker: &PostBootWorker) {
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
    let has_task_logs = worker.db_path.parent().is_some_and(|dir| {
        std::fs::symlink_metadata(dir.join("task_logs")).is_ok_and(|m| m.is_dir())
    });
    if !has_task_logs && !worker.need_deferred_integrity {
        return;
    }
    let ro_conn = match open_readonly_connection(&worker.db_path) {
        Ok(conn) => conn,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "post-boot maintenance could not open read-only connection"
            );
            return;
        }
    };
    if has_task_logs && !is_cancelled(signal) {
        cleanup_orphaned_logs(&ro_conn, &worker.db_path);
    }
    if worker.need_deferred_integrity && !is_cancelled(signal) {
        let check_res = verify_db_integrity(&ro_conn, &worker.db_path);
        drop(ro_conn);
        match check_res {
            Ok(()) => {
                worker.integrity_verified.store(true, Ordering::Release);
                if !is_cancelled(signal) {
                    persist_last_full_check_async(&worker.writer_tx, now_unix_ms());
                }
            }
            Err(err) => record_integrity_fault(
                &worker.integrity_fault,
                &worker.fault_listener,
                &worker.event_ring,
                &worker.latest_cursor,
                &err,
            ),
        }
    }
}

fn persist_last_full_check_async(writer_tx: &mpsc::SyncSender<WriterMessage>, now_ms: i64) {
    let (reply_tx, reply_rx) = mpsc::sync_channel(1);
    let task: crate::WriteTask = Box::new(move |conn| {
        let res = record_full_integrity_verified_on(conn, now_ms);
        if let Err(err) = &res {
            tracing::warn!(
                key = err.key.as_key(),
                "could not persist storage.last_full_integrity_check_ms"
            );
        }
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

fn record_integrity_fault(
    fault_slot: &Mutex<Option<BistreError>>,
    listener_slot: &Mutex<Option<IntegrityFaultListener>>,
    event_ring: &EventReplayRing,
    latest_cursor: &AtomicU64,
    err: &BistreError,
) {
    let detail = err
        .detail_code
        .clone()
        .unwrap_or_else(|| STORAGE_DETAIL_CORRUPT.to_owned());
    tracing::error!(
        kind = ?StorageErrorKind::StorageCorrupt,
        key = err.key.as_key(),
        detail = %detail,
        "deferred storage integrity verification detected corruption"
    );
    *lock_or_recover(fault_slot, "integrity_fault") = Some(err.clone());
    let cursor = latest_cursor.fetch_add(1, Ordering::AcqRel) + 1;
    event_ring.push(CursorEventRecord {
        cursor,
        thread_id: None,
        event: EngineEvent::DiagnosticRaised {
            key: err.key,
            detail_code: Some(detail),
        },
        created_at_ms: now_unix_ms(),
    });
    let listener = lock_or_recover(listener_slot, "integrity_fault_listener").clone();
    if let Some(cb) = listener {
        cb(err);
    }
}

impl StorageHandle {
    /// Returns which startup integrity verification path ran during [`StorageHandle::open`].
    #[must_use]
    pub fn startup_integrity_mode(&self) -> StartupIntegrityMode {
        self.post_boot.mode
    }

    /// Returns the corruption error detected by deferred or explicit integrity verification, if any.
    #[must_use]
    pub fn background_integrity_fault(&self) -> Option<BistreError> {
        lock_or_recover(&self.post_boot.integrity_fault, "integrity_fault").clone()
    }

    /// Registers a listener invoked when deferred or explicit integrity verification detects corruption.
    /// If a fault was already recorded before registration, the listener is invoked immediately.
    pub fn set_integrity_fault_listener(&self, listener: IntegrityFaultListener) {
        let existing = {
            let mut slot =
                lock_or_recover(&self.post_boot.fault_listener, "integrity_fault_listener");
            let existing =
                lock_or_recover(&self.post_boot.integrity_fault, "integrity_fault").clone();
            let invoke = existing.as_ref().map(|_| Arc::clone(&listener));
            *slot = Some(listener);
            existing.zip(invoke)
        };
        if let Some((err, cb)) = existing {
            cb(&err);
        }
    }

    /// Runs full `verify_db_integrity` immediately on a dedicated read-only connection off the
    /// single-writer thread, updating `bootstrap_integrity_verified()` and
    /// `storage.last_full_integrity_check_ms` on success or recording a `StorageCorrupt` fault on failure.
    pub fn verify_integrity_now(&self) -> BistreResult<()> {
        let ro_conn = open_readonly_connection(&self.db_path)?;
        let res = verify_db_integrity(&ro_conn, &self.db_path);
        drop(ro_conn);
        match res {
            Ok(()) => {
                self.post_boot
                    .integrity_verified
                    .store(true, Ordering::Release);
                let now_ms = now_unix_ms();
                if let Err(err) =
                    self.write(move |conn| record_full_integrity_verified_on(conn, now_ms))
                {
                    tracing::warn!(
                        key = err.key.as_key(),
                        "could not persist storage.last_full_integrity_check_ms after explicit check"
                    );
                }
                Ok(())
            }
            Err(err) => {
                record_integrity_fault(
                    &self.post_boot.integrity_fault,
                    &self.post_boot.fault_listener,
                    &self.event_ring,
                    &self.latest_cursor,
                    &err,
                );
                Err(err)
            }
        }
    }

    /// Triggers any pending one-shot post-boot maintenance (`cleanup_orphaned_logs` and deferred
    /// `verify_db_integrity`) immediately and waits for completion.
    pub fn flush_post_boot_maintenance(&self) {
        self.post_boot.transition_and_join(PostBootSignal::RunNow);
    }
}
