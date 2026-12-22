//! Local-first canonical SQLite WAL + FTS5 storage layer (ADR-0004).
//!
//! Architecture invariants:
//! - Dedicated single-writer actor thread behind a bounded `SyncSender` (zero write-write `SQLITE_BUSY`).
//! - Bounded persistent read-only connection pool (2..=4 readers) with `prepare_cached` and an
//!   explicit quiesce hook so `wal_checkpoint(TRUNCATE)` never stalls with `busy = 1`.
//! - Expand-Contract additive migrations inside `BEGIN IMMEDIATE` + `PRAGMA foreign_key_check` + `PRAGMA quick_check`.
//! - Explicit `SQLITE_FULL` translation to `DiagnosticKey::StorageDiskFull`.

mod batch_import;
mod bg_tasks;
mod boot_snapshot;
mod catalog_repo;
pub mod durability;
mod fork_plan;
mod grounding_queries;
pub mod harness;
mod harness_recovery;
mod maintenance;
mod migrations;
mod node_lookup;
mod project_repo;
mod prompt_repo;
mod read_pool;
mod schema;
mod search;
#[cfg(test)]
mod tests;
mod thread_batch_repo;
mod thread_commit;
mod thread_queries;
mod thread_repo;
mod tool_commit;
pub mod wal_maintenance;
mod wallet_breakdown_repo;
mod wallet_repo;

use bistre_protocol::lock_or_recover;
use boot_snapshot::{get_kv_meta_on, health_on, load_draft_on, load_settings_on};
use catalog_repo::normalize_topic;
use durability::{
    StorageErrorKind, append_os_suffix, classify_storage_error, enable_fts5_secure_delete,
    harden_sqlite_sidecars, map_sqlite_err, open_writer_connection, reopen_writer,
};
#[cfg(test)]
use maintenance::restore;
use maintenance::{backup, forensic_scrub, post_boot};
use migrations::{schema_v16, schema_v17, schema_v18, schema_v19, schema_v20, schema_v21};
use read_pool::{PooledReader, ReadPool};
use schema::{
    ensure_default_assistant_if_empty, ensure_default_workspace, run_migrations,
    seed_builtin_providers_once,
};

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::JoinHandle;
use std::time::{Instant, SystemTime, UNIX_EPOCH};

use bistre_protocol::{
    AppSettings, AssistantPatch, AssistantRecord, BistreError, BistreResult, DiagnosticKey,
    DraftRecord, MoneyMicros, NodeRecord, NodeRole, ProjectRecord, ProviderDialect, ProviderPatch,
    ProviderProfile, ThreadMode, ThreadPatch, ThreadSummary, ensure_private_dir,
    rewrite_relocatable_kv,
};
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

pub use batch_import::{ImportedNodeInput, ImportedThreadInput, SettingsBundleTxInput};
pub use durability::{
    ConnectionRole, FULL_INTEGRITY_CHECK_MAX_BYTES, STORAGE_DETAIL_CORRUPT,
    STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED, STORAGE_DETAIL_READONLY, configure_sqlite_connection,
    sanitize_portable_meta,
};
pub use harness::{AgentRunUpdate, AttachmentRef, CreateAgentRunParams};
pub use harness_recovery::InterruptedRecoveryBatch;
pub use maintenance::post_boot::{IntegrityFaultListener, StartupIntegrityMode};
pub use migrations::scoped_search::ScopedHistoryQuery;
pub use migrations::subagent_repo::{SubagentMailboxMessage, SubagentTranscriptNode};
pub use node_lookup::{LiveAttachmentRefs, MAX_NODE_ROLE_LOOKUP_IDS};
pub use read_pool::ReadPoolQuiesceGuard;
pub use schema_v17::PendingRemoteDeletion;
pub use schema_v18::{ToolExecutionIntent, ToolIntentState};
pub use thread_commit::AtomicAssistantCommit;
pub use thread_queries::{
    CheckpointMetadata, LiveStorageRefSnapshot, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry,
};
pub use tool_commit::{AtomicToolPostDispatch, AtomicToolPreDispatch, ToolStepSettlement};

/// Current canonical SQLite schema version (`PRAGMA user_version`).
pub const CURRENT_SCHEMA_VERSION: u32 = 21;

/// Default assistant identifier seeded strictly when a fresh install has zero assistants.
pub const DEFAULT_ASSISTANT_ID: &str = "default_assistant";
/// Default topic assigned to new threads when unspecified.
pub const DEFAULT_TOPIC: &str = "general";

/// The workspace that holds every chat outside a project.
pub const DEFAULT_WORKSPACE_ID: &str = "00000000-0000-7000-8000-000000000001";
const DEFAULT_WORKSPACE_NAME: &str = "Default Workspace";
const KV_APP_SETTINGS_KEY: &str = "app_settings_v1";
const KV_PROVIDERS_SEEDED_KEY: &str = "providers_seeded_v1";
const KV_OPENROUTER_SEEDED_KEY: &str = "providers_seeded_openrouter";

/// Result of a `PRAGMA wal_checkpoint(TRUNCATE)` invocation.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct CheckpointStats {
    pub busy: i64,
    pub log_frames: i64,
    pub checkpointed_frames: i64,
}

/// Summary metrics reported by storage for engine health snapshots.
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct StorageHealth {
    pub schema_version: u32,
    pub wal_mode_active: bool,
    pub thread_count: u64,
    pub node_count: u64,
}

pub(crate) type WriteTask = Box<dyn FnOnce(&mut Connection) + Send + 'static>;

pub(crate) enum WriterMessage {
    Execute(WriteTask),
    Shutdown {
        reply: mpsc::SyncSender<BistreResult<CheckpointStats>>,
        mark_clean: bool,
    },
}
/// Deepest branch [`StorageHandle::list_branch`] walks (a guard against cycles).
pub const MAX_BRANCH_DEPTH: i64 = 100_000;

/// Thread-safe handle to the local Bistre SQLite WAL database.
#[derive(Debug)]
pub struct StorageHandle {
    db_path: PathBuf,
    writer_tx: mpsc::SyncSender<WriterMessage>,
    writer_thread: Mutex<Option<JoinHandle<()>>>,
    read_pool: ReadPool,
    /// Monotonic latest `engine_events_log.cursor` maintained in memory for O(1) lookups.
    latest_cursor: Arc<AtomicU64>,
    /// Bounded full-event ring buffer for lossless reconnect replay (`A-034`).
    event_ring: Arc<harness_recovery::EventReplayRing>,
    /// Startup integrity state and one-shot deferred post-boot maintenance controller.
    post_boot: post_boot::PostBootState,
    /// Cached `search.fts_stale` flag so `search_nodes` avoids a `kv_meta` lookup per query.
    fts_stale: Arc<AtomicBool>,
    /// Whether `nodes_fts` accepted `secure-delete = 1` at open.
    fts_secure_delete: bool,
    /// Total synchronous write transactions executed on the writer thread.
    write_commits: Arc<AtomicU64>,
    /// Coalesces rapid back-to-back deletes into a single background forensic scrub pass.
    forensic_scrub_deadline: Arc<Mutex<Option<Instant>>>,
    /// Tracks whether `.pre-v*.bak` files may exist on disk so steady-state deletes skip `read_dir` (`EVO-01`).
    has_pre_migration_backups: Arc<AtomicBool>,
}

impl StorageHandle {
    /// Opens or creates the canonical SQLite WAL database at `db_path`,
    /// applies role-aware WAL PRAGMAs, executes Expand-Contract migrations, and runs a
    /// one-time bootstrap integrity check.
    pub fn open(db_path: impl AsRef<Path>) -> BistreResult<Arc<Self>> {
        Self::open_with_sync(db_path.as_ref(), false)
    }

    /// Ephemeral test-only handle using `PRAGMA synchronous = OFF` to skip per-commit `fsync`
    /// on non-durability tests while preserving WAL, schema migrations, FTS5, and FK checks.
    #[doc(hidden)]
    pub fn open_test_ephemeral(db_path: impl AsRef<Path>) -> BistreResult<Arc<Self>> {
        Self::open_with_sync(db_path.as_ref(), true)
    }

    fn open_with_sync(db_path: &Path, fast_test_sync: bool) -> BistreResult<Arc<Self>> {
        let db_path = db_path.to_path_buf();
        if let Some(parent) = db_path.parent()
            && !parent.as_os_str().is_empty()
        {
            ensure_private_dir(parent).map_err(|_| {
                BistreError::with_detail(DiagnosticKey::InternalError, "create_storage_dir")
            })?;
        }

        let wal_clean_before_open = post_boot::is_wal_absent_or_empty(&db_path);
        let mut writer_conn = open_writer_connection(&db_path, true)?;
        configure_sqlite_connection(&writer_conn, ConnectionRole::ReadWrite)?;
        writer_conn.set_prepared_statement_cache_capacity(64);
        if fast_test_sync {
            writer_conn
                .execute_batch("PRAGMA synchronous = OFF; PRAGMA temp_store = MEMORY;")
                .map_err(map_sqlite_err)?;
        }
        let migrated = run_migrations(&mut writer_conn, &db_path)?;
        let startup = post_boot::evaluate_startup_integrity(
            &writer_conn,
            &db_path,
            migrated,
            wal_clean_before_open,
        )?;
        ensure_default_workspace(&writer_conn)?;
        ensure_default_assistant_if_empty(&writer_conn)?;
        seed_builtin_providers_once(&writer_conn)?;
        schema_v21::purge_legacy_builtin_prompts(&writer_conn)?;
        // Rebuild any stale FTS5 index BEFORE enabling `secure-delete = 1` so the rebuild never
        // resets `secure-delete` back to default (`R2-S5`).
        let fts_is_stale = search::rebuild_stale_search_index(&mut writer_conn);
        let fts_secure_delete = enable_fts5_secure_delete(&writer_conn)?;
        // Start armed so the first forensic delete prunes any `.pre-v*.bak` on disk, then clears
        // the flag so steady-state deletes skip `read_dir` walks (`EVO-01`).
        let has_pre_migration_backups = Arc::new(AtomicBool::new(true));
        forensic_scrub::run_pending_forensic_scrub_with_quiesce(
            &writer_conn,
            &db_path,
            fts_secure_delete,
            None,
            Some(&has_pre_migration_backups),
        )?;
        let seed_cursor = harness_recovery::seed_latest_cursor(&writer_conn)?;
        harden_sqlite_sidecars(&db_path);
        let read_pool = ReadPool::new(db_path.clone())?;

        let forensic_scrub_deadline = Arc::new(Mutex::new(None));
        let loop_flags = forensic_scrub::WriterLoopFlags {
            fts_secure_delete,
            clean_shutdown_active: startup.clean_shutdown_active,
        };
        let (writer_tx, handle) = forensic_scrub::spawn_writer_thread(
            writer_conn,
            db_path.clone(),
            read_pool.clone(),
            Arc::clone(&forensic_scrub_deadline),
            Arc::clone(&has_pre_migration_backups),
            loop_flags,
        )?;

        let latest_cursor = Arc::new(AtomicU64::new(seed_cursor));
        let event_ring = Arc::new(harness_recovery::EventReplayRing::default());
        let post_boot = post_boot::PostBootState::spawn(
            db_path.clone(),
            &startup,
            writer_tx.clone(),
            Arc::clone(&event_ring),
            Arc::clone(&latest_cursor),
        );

        Ok(Arc::new(Self {
            db_path,
            writer_tx,
            writer_thread: Mutex::new(Some(handle)),
            read_pool,
            latest_cursor,
            event_ring,
            post_boot,
            fts_stale: Arc::new(AtomicBool::new(fts_is_stale)),
            fts_secure_delete,
            write_commits: Arc::new(AtomicU64::new(0)),
            forensic_scrub_deadline,
            has_pre_migration_backups,
        }))
    }

    /// Total synchronous write transactions executed on the single-writer thread since `open`.
    #[doc(hidden)]
    #[must_use]
    pub fn write_commit_count(&self) -> u64 {
        self.write_commits.load(Ordering::Acquire)
    }

    /// Whether full deep integrity verification has completed for this handle.
    ///
    /// Immediately `true` after a schema migration; on clean or unclean non-migrated restarts,
    /// deep page integrity is verified asynchronously (or via [`Self::verify_integrity_now`])
    /// and this flips to `true` once that full check succeeds.
    #[must_use]
    pub fn bootstrap_integrity_verified(&self) -> bool {
        self.post_boot.is_verified()
    }

    /// Executes `f` inside an `IMMEDIATE` transaction on the single-writer actor thread.
    pub(crate) fn write_tx<T, F>(&self, f: F) -> BistreResult<T>
    where
        T: Send + 'static,
        F: FnOnce(&rusqlite::Transaction<'_>) -> BistreResult<T> + Send + 'static,
    {
        self.write(move |conn| {
            let tx = durability::immediate_tx(conn)?;
            let out = f(&tx)?;
            tx.commit().map_err(map_sqlite_err)?;
            Ok(out)
        })
    }

    /// Executes a synchronous write closure on the single-writer actor thread.
    fn write<T, F>(&self, f: F) -> BistreResult<T>
    where
        T: Send + 'static,
        F: FnOnce(&mut Connection) -> BistreResult<T> + Send + 'static,
    {
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        let db_path = self.db_path.clone();
        let write_commits = Arc::clone(&self.write_commits);
        let task: WriteTask = Box::new(move |conn| {
            let outcome = f(conn);
            if outcome.is_ok() {
                write_commits.fetch_add(1, Ordering::Release);
            }
            if outcome
                .as_ref()
                .is_err_and(|e| classify_storage_error(e) == StorageErrorKind::StorageIoError)
            {
                reopen_writer(conn, &db_path);
            }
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

    /// Enqueues a write closure onto the single-writer actor without blocking the caller.
    /// Returns `Ok(true)` if queued, `Ok(false)` when the bounded writer queue is full,
    /// preserving strict FIFO ordering relative to subsequent `write` calls.
    fn try_write_queued<F>(&self, label: &'static str, f: F) -> BistreResult<bool>
    where
        F: FnOnce(&mut Connection) -> BistreResult<()> + Send + 'static,
    {
        let db_path = self.db_path.clone();
        let task: WriteTask = Box::new(move |conn| {
            let outcome = f(conn);
            if let Err(err) = outcome {
                if classify_storage_error(&err) == StorageErrorKind::StorageIoError {
                    reopen_writer(conn, &db_path);
                }
                tracing::warn!(
                    op = label,
                    key = err.key.as_key(),
                    "queued sqlite write failed"
                );
            }
        });
        match self.writer_tx.try_send(WriterMessage::Execute(task)) {
            Ok(()) => Ok(true),
            Err(mpsc::TrySendError::Full(_)) => Ok(false),
            Err(mpsc::TrySendError::Disconnected(_)) => {
                Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized))
            }
        }
    }

    /// Borrows a warm read-only connection from the bounded pool; callers drop it promptly.
    fn open_reader(&self) -> BistreResult<PooledReader> {
        self.read_pool.checkout()
    }

    /// Drains idle pooled readers and blocks new checkouts until the guard drops so WAL
    /// truncation (`wal_checkpoint(TRUNCATE)`) never gets pinned by cached statements.
    pub fn quiesce_read_pool(&self) -> ReadPoolQuiesceGuard {
        self.read_pool.quiesce()
    }

    /// Returns live WAL and count diagnostics.
    pub fn health(&self) -> BistreResult<StorageHealth> {
        let conn = self.open_reader()?;
        health_on(&conn)
    }

    /// Returns the filesystem path of the SQLite database file.
    pub fn db_path(&self) -> &Path {
        &self.db_path
    }

    /// Returns the parent `data_dir` owning this database file, when non-empty.
    pub(crate) fn data_dir(&self) -> Option<&Path> {
        self.db_path.parent().filter(|p| !p.as_os_str().is_empty())
    }

    /// Computes total on-disk bytes consumed by the SQLite DB plus WAL/SHM sidecar files.
    pub fn storage_file_size_bytes(&self) -> u64 {
        let mut total = std::fs::metadata(&self.db_path).map_or(0, |m| m.len());
        let wal = append_os_suffix(&self.db_path, "-wal");
        let shm = append_os_suffix(&self.db_path, "-shm");
        total = total.saturating_add(std::fs::metadata(wal).map_or(0, |m| m.len()));
        total = total.saturating_add(std::fs::metadata(shm).map_or(0, |m| m.len()));
        total
    }

    /// Upserts a persistent unsent draft for `thread_id`.
    pub fn save_draft(&self, thread_id: String, text: String) -> BistreResult<DraftRecord> {
        let now = now_unix_ms();
        self.write(move |conn| {
            conn.execute(
                "INSERT INTO drafts (thread_id, text, updated_at_ms)
                 VALUES (?1, ?2, ?3)
                 ON CONFLICT(thread_id) DO UPDATE SET text = excluded.text, updated_at_ms = excluded.updated_at_ms",
                params![thread_id, text, now],
            )
            .map_err(map_sqlite_err)?;
            Ok(DraftRecord {
                thread_id,
                text,
                updated_at_ms: now,
            })
        })
    }

    /// Loads the persisted unsent draft for `thread_id`, if present.
    pub fn load_draft(&self, thread_id: &str) -> BistreResult<Option<DraftRecord>> {
        let conn = self.open_reader()?;
        load_draft_on(&conn, thread_id)
    }

    /// Loads persisted application settings from `kv_meta`, returning defaults when absent.
    pub fn load_settings(&self) -> BistreResult<AppSettings> {
        let conn = self.open_reader()?;
        load_settings_on(&conn)
    }

    /// Saves validated application settings atomically in `kv_meta`.
    pub fn save_settings(&self, mut settings: AppSettings) -> BistreResult<AppSettings> {
        clamp_settings(&mut settings);
        let encoded = serde_json::to_string(&settings).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InternalError, "serialize_settings")
        })?;
        self.write(move |conn| {
            upsert_kv_meta_on(conn, KV_APP_SETTINGS_KEY, &encoded)?;
            Ok(settings)
        })
    }

    /// Reads an arbitrary JSON/text metadata value from `kv_meta`.
    pub fn get_kv_meta(&self, key: &str) -> BistreResult<Option<String>> {
        let conn = self.open_reader()?;
        let val = get_kv_meta_on(&conn, key)?;
        Ok(val.map(|v| rewrite_relocatable_kv(key, v, self.data_dir(), false)))
    }

    /// Writes an arbitrary JSON/text metadata value into `kv_meta`.
    pub fn set_kv_meta(&self, key: String, value: String) -> BistreResult<()> {
        if key.trim().is_empty() {
            return Err(BistreError::new(DiagnosticKey::InvalidInput));
        }
        let stored = rewrite_relocatable_kv(&key, value, self.data_dir(), true);
        self.write(move |conn| upsert_kv_meta_on(conn, &key, &stored))
    }

    /// Deletes a key from `kv_meta`.
    pub fn delete_kv_meta(&self, key: String) -> BistreResult<()> {
        self.write(move |conn| boot_snapshot::delete_kv_meta_on(conn, &key))
    }

    fn send_shutdown(&self, mark_clean: bool) -> mpsc::Receiver<BistreResult<CheckpointStats>> {
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        if self
            .writer_tx
            .send(WriterMessage::Shutdown {
                reply: reply_tx,
                mark_clean,
            })
            .is_err()
        {
            tracing::debug!("storage writer already stopped");
        }
        reply_rx
    }

    /// Cleanly cancels deferred post-boot maintenance, flushes any pending forensic scrub,
    /// drains pooled readers and the single-writer actor, persists `storage.clean_shutdown = 1`,
    /// then truncates the WAL file.
    pub fn shutdown(&self) -> BistreResult<CheckpointStats> {
        self.shutdown_with_clean(true)
    }

    /// Stops deferred post-boot maintenance, flushes any pending forensic scrub, drains pooled
    /// readers and the single-writer actor, persists or clears `storage.clean_shutdown` according
    /// to `clean`, then truncates the WAL file.
    pub fn shutdown_with_clean(&self, clean: bool) -> BistreResult<CheckpointStats> {
        self.post_boot.cancel_and_join();
        if let Err(err) = self.flush_forensic_scrub() {
            tracing::warn!(
                key = err.key.as_key(),
                "forensic scrub flush before shutdown failed"
            );
        }
        let _quiesce = self.read_pool.quiesce();
        self.read_pool.drain_idle();
        let stats = self
            .send_shutdown(clean)
            .recv()
            .unwrap_or_else(|_| Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized)));
        if let Some(handle) = lock_or_recover(&self.writer_thread, "writer_thread").take() {
            join_writer(handle);
        }
        stats
    }
}

impl Drop for StorageHandle {
    fn drop(&mut self) {
        self.post_boot.cancel_and_join();
        self.event_ring.clear();
        self.read_pool.drain_idle();
        if let Some(handle) = lock_or_recover(&self.writer_thread, "writer_thread").take() {
            let _reply_rx = self.send_shutdown(false);
            join_writer(handle);
        }
    }
}

pub(crate) fn clamp_settings(settings: &mut AppSettings) {
    settings.font_size_px = settings.font_size_px.clamp(12, 28);
    settings.line_height_bps = settings.line_height_bps.clamp(13_000, 20_000);
    settings.reading_width_px = settings.reading_width_px.clamp(600, 1120);
    settings.wallet_daily_ceiling_micros = settings
        .wallet_daily_ceiling_micros
        .map(|ceiling| ceiling.max(MoneyMicros::ZERO));
}

pub(crate) fn upsert_kv_meta_on(conn: &Connection, key: &str, value: &str) -> BistreResult<()> {
    conn.execute(
        "INSERT INTO kv_meta (key, value) VALUES (?1, ?2)
         ON CONFLICT(key) DO UPDATE SET value = excluded.value",
        params![key, value],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}

fn clean_opt_string(opt: Option<String>) -> Option<String> {
    opt.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty())
}

pub(crate) fn immediate_tx(conn: &mut Connection) -> BistreResult<rusqlite::Transaction<'_>> {
    conn.transaction_with_behavior(rusqlite::TransactionBehavior::Immediate)
        .map_err(map_sqlite_err)
}

pub(crate) fn run_tx<T, F>(conn: &mut Connection, op: F) -> BistreResult<T>
where
    F: FnOnce(&rusqlite::Transaction<'_>) -> BistreResult<T>,
{
    let tx = immediate_tx(conn)?;
    let out = op(&tx)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(out)
}

pub(crate) fn query_all<T, P, F>(conn: &Connection, sql: &str, p: P, f: F) -> BistreResult<Vec<T>>
where
    P: rusqlite::Params,
    F: FnMut(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
{
    let mut stmt = conn.prepare_cached(sql).map_err(map_sqlite_err)?;
    let rows = stmt.query_map(p, f).map_err(map_sqlite_err)?;
    rows.collect::<Result<Vec<_>, _>>().map_err(map_sqlite_err)
}

pub(crate) fn query_opt<T, P, F>(
    conn: &Connection,
    sql: &str,
    p: P,
    f: F,
) -> BistreResult<Option<T>>
where
    P: rusqlite::Params,
    F: FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
{
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_row(p, f)
        .optional()
        .map_err(map_sqlite_err)
}

pub(crate) fn query_one<T, P, F>(conn: &Connection, sql: &str, p: P, f: F) -> BistreResult<T>
where
    P: rusqlite::Params,
    F: FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
{
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_row(p, f)
        .map_err(map_sqlite_err)
}

fn opt_i64_to_u32(val: Option<i64>) -> Option<u32> {
    match val.map(u32::try_from) {
        Some(Ok(v)) => Some(v),
        Some(Err(_)) | None => None,
    }
}

fn map_thread_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ThreadSummary> {
    let mode_raw: String = row.get(3)?;
    let pinned_int: i64 = row.get(6)?;
    let temp: Option<i64> = row.get(11)?;
    let max_tok: Option<i64> = row.get(12)?;
    let top_p: Option<i64> = row.get(13)?;
    Ok(ThreadSummary {
        id: row.get(0)?,
        workspace_id: row.get(1)?,
        title: row.get(2)?,
        mode: ThreadMode::parse(&mode_raw),
        topic: row.get(4)?,
        assistant_id: row.get(5)?,
        is_pinned: pinned_int != 0,
        active_head_node_id: row.get(7)?,
        provider_id_override: row.get(8)?,
        model_id_override: row.get(9)?,
        system_prompt_override: row.get(10)?,
        temperature_milli: opt_i64_to_u32(temp),
        max_output_tokens: opt_i64_to_u32(max_tok),
        top_p_milli: opt_i64_to_u32(top_p),
        created_at_ms: row.get(14)?,
        updated_at_ms: row.get(15)?,
    })
}

fn now_unix_ms() -> i64 {
    match SystemTime::now().duration_since(UNIX_EPOCH) {
        Ok(d) => i64::try_from(d.as_millis()).unwrap_or(i64::MAX),
        Err(_) => 0,
    }
}

/// Joins the single-writer thread; a panic there is reported, never swallowed.
fn join_writer(handle: JoinHandle<()>) {
    if handle.join().is_err() {
        tracing::error!("storage writer thread panicked");
    }
}
