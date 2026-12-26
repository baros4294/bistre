//! Local-first canonical SQLite WAL + FTS5 storage layer (Schema v1).
//!
//! Architecture invariants:
//! - Dedicated single-writer actor thread behind a bounded `SyncSender` (zero write-write `SQLITE_BUSY`).
//! - Bounded persistent read-only connection pool (2..=4 readers) with `prepare_cached` and an
//!   explicit quiesce hook so `wal_checkpoint(TRUNCATE)` never stalls with `busy = 1`.
//! - Single unified scrubbable Schema v1 (`PRAGMA user_version = 1`) with `nodes` + `dag_edges` +
//!   `dag_refs` + `todo_items`, FTS5 `pgsz = 4096` on `nodes_fts`/`nodes_fts_cjk`, and
//!   `secure-delete = 1` on `memory_entries_fts`.
//! - Explicit `SQLITE_FULL` translation to `DiagnosticKey::StorageDiskFull`.

mod batch_import;
mod bg_tasks;
mod boot_snapshot;
mod catalog_repo;
mod dag;
pub mod durability;
pub use bistre_protocol::failpoints;
pub use bistre_protocol::{fail_point_bail, fail_point_hit};
mod fork_plan;
mod grounding_queries;
pub mod harness;
mod harness_recovery;
mod hybrid_search;
mod maintenance;
mod node_lookup;
mod prompt_repo;
mod read_pool;
mod remote_deletions;
mod schema;
mod scoped_search;
pub mod search;
mod steering_repo;
mod subagent_repo;
#[cfg(feature = "test-support")]
#[path = "tests/test_support_helpers.rs"]
mod test_support_helpers;
#[cfg(test)]
mod tests;
#[cfg(feature = "test-support")]
pub use test_support_helpers::build_legacy_schema_fixture;
mod thread_batch_repo;
mod thread_commit;
mod thread_queries;
mod thread_repo;
mod thread_snapshot;
mod todo_repo;
mod tool_commit;
mod tool_intents;
pub mod wal_maintenance;
mod wallet_breakdown_repo;
mod wallet_repo;

use bistre_protocol::lock_or_recover;
pub(crate) use boot_snapshot::set_kv_meta_on as upsert_kv_meta_on;
use boot_snapshot::{get_kv_meta_on, health_on, load_draft_on, load_settings_on};
use catalog_repo::normalize_topic;
pub(crate) use durability::immediate_tx;
use durability::{
    StorageErrorKind, append_os_suffix, classify_storage_error, map_sqlite_err, reopen_writer,
};
use maintenance::backup;
#[cfg(test)]
use maintenance::restore;
pub use maintenance::{ExportBranchScope, ThreadExportOptions};
use read_pool::{PooledReader, ReadPool};

use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};
use std::thread::JoinHandle;
use std::time::{SystemTime, UNIX_EPOCH};

use bistre_protocol::{
    AppSettings, AssistantPatch, AssistantRecord, BistreError, BistreResult, DiagnosticKey,
    DraftRecord, MoneyMicros, NodeRecord, NodeRole, ProviderDialect, ProviderPatch,
    ProviderProfile, ThreadMode, ThreadPatch, ThreadSummary, rewrite_relocatable_kv,
};
use rusqlite::{Connection, OptionalExtension, params};
use uuid::Uuid;

pub use batch_import::{ImportedNodeInput, ImportedThreadInput, SettingsBundleTxInput};
pub use dag::STORAGE_DETAIL_HEAD_CONFLICT;
pub use durability::{
    BackgroundIntegrityOutcome, ConnectionRole, FULL_INTEGRITY_CHECK_MAX_BYTES,
    STORAGE_DETAIL_CORRUPT, STORAGE_DETAIL_DOWNGRADE_UNSUPPORTED, STORAGE_DETAIL_READONLY,
    configure_sqlite_connection, sanitize_portable_meta,
};
pub use harness::{AgentRunUpdate, AttachmentRef, CreateAgentRunParams};
pub use harness_recovery::InterruptedRecoveryBatch;
pub use hybrid_search::HybridSearchQuery;
pub use maintenance::restore::StagedDatabaseRestore;
pub use node_lookup::{LiveAttachmentRefs, MAX_NODE_ROLE_LOOKUP_IDS, RenderProjectionSnapshot};
pub use read_pool::ReadPoolQuiesceGuard;
pub use remote_deletions::PendingRemoteDeletion;
pub use scoped_search::{MemoryAccessScope, ScopedHistoryQuery};
pub use subagent_repo::{SubagentMailboxMessage, SubagentTranscriptNode};
pub use thread_commit::{
    AtomicAssistantCommit, AtomicCommitResult, AtomicRunCompletion, AtomicTurnFinalization,
    AtomicWalletSettlement,
};
pub use thread_queries::{
    CheckpointMetadata, LiveStorageRefSnapshot, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry,
};
pub use thread_snapshot::StorageThreadSnapshot;
pub use tool_commit::{AtomicToolPostDispatch, AtomicToolPreDispatch, ToolStepSettlement};
pub use tool_intents::{ToolExecutionIntent, ToolIntentState};

pub use bistre_protocol::{
    CreateTodoInput, DagNode, DagRef, NodeId, NodeKind, NodePayload, PlanScope, TodoItemRecord,
    TodoProofKind, TodoProofLink, TodoStatus, UpdateTodoPatch,
};

/// Current canonical SQLite schema version (`PRAGMA user_version`).
pub const CURRENT_SCHEMA_VERSION: u32 = 1;

/// Default assistant identifier seeded strictly when a fresh install has zero assistants.
pub const DEFAULT_ASSISTANT_ID: &str = "default_assistant";
/// Default topic assigned to new threads when unspecified.
pub const DEFAULT_TOPIC: &str = "general";
/// Default workspace identifier assigned to threads.
pub const DEFAULT_WORKSPACE_ID: &str = "00000000-0000-7000-8000-000000000001";

const KV_APP_SETTINGS_KEY: &str = "app_settings_v1";
const KV_PROVIDERS_SEEDED_KEY: &str = "providers_seeded_v1";
const KV_OPENROUTER_SEEDED_KEY: &str = "providers_seeded_openrouter";

pub use bistre_protocol::{CheckpointStats, StorageHealth};

pub(crate) type WriteTask = Box<dyn FnOnce(BistreResult<&mut Option<Connection>>) + Send + 'static>;

pub(crate) enum WriterMessage {
    Execute(WriteTask),
    ShrinkMemory {
        reply: mpsc::SyncSender<BistreResult<()>>,
    },
    Shutdown {
        mark_clean: bool,
        reply: mpsc::SyncSender<BistreResult<CheckpointStats>>,
    },
}

/// Deepest branch [`StorageHandle::list_branch`] walks (a guard against cycles).
pub const MAX_BRANCH_DEPTH: i64 = 100_000;

const WRITER_QUEUE_CAPACITY: usize = 256;

fn shutdown_writer_conn(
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

fn spawn_writer_thread(
    conn: Option<Connection>,
    db_path: PathBuf,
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
                    WriterMessage::Execute(task) => {
                        if deferred_open {
                            match durability::open_configured_writer_clean(&db_path) {
                                Ok(c) => {
                                    slot = Some(c);
                                    deferred_open = false;
                                }
                                Err(err) => {
                                    tracing::warn!(
                                        key = err.key.as_key(),
                                        "deferred writer open failed"
                                    );
                                    task(Err(err));
                                    continue;
                                }
                            }
                        }
                        if deferred_pragmas && let Some(c) = slot.as_ref() {
                            match durability::apply_deferred_writer_pragmas(c) {
                                Ok(()) => deferred_pragmas = false,
                                Err(err) => {
                                    tracing::warn!(
                                        key = err.key.as_key(),
                                        "deferred writer pragma setup failed"
                                    );
                                    task(Err(err));
                                    continue;
                                }
                            }
                        }
                        has_written = true;
                        task(Ok(&mut slot));
                    }
                    WriterMessage::ShrinkMemory { reply } => {
                        let outcome = match slot.as_ref() {
                            Some(c) => durability::exec_batch(c, "PRAGMA shrink_memory;"),
                            None if deferred_open => Ok(()),
                            None => Err(writer_poisoned_error()),
                        };
                        if reply.send(outcome).is_err() {
                            tracing::debug!("storage shrink_memory reply receiver dropped");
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

fn shutdown_unopened_writer(
    db_path: &Path,
    read_pool: &ReadPool,
    mark_clean: bool,
    baseline_meta: (u64, bool),
) -> BistreResult<CheckpointStats> {
    if durability::wal_is_absent_or_empty(db_path) {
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
    shutdown_writer_conn(&conn, db_path, read_pool, false, mark_clean, baseline_meta)
}

#[derive(Debug)]
enum WriterLifecycle {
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

/// Thread-safe handle to the local Bistre SQLite WAL database.
#[derive(Debug)]
pub struct StorageHandle {
    db_path: PathBuf,
    writer: Mutex<WriterLifecycle>,
    read_pool: ReadPool,
    /// Monotonic latest `engine_events_log.cursor` maintained in memory for O(1) lookups.
    latest_cursor: Arc<AtomicU64>,
    /// Monotonic counter incremented on every live database swap (`commit_staged_restore`).
    storage_epoch: Arc<AtomicU64>,
    /// Bounded full-event ring buffer for lossless reconnect replay.
    event_ring: Arc<harness_recovery::EventReplayRing>,
    /// Cached `search.fts_stale` flag so `search_nodes` avoids a `kv_meta` lookup per query.
    fts_stale: Arc<AtomicBool>,
    /// Cached `nodes_cjk_ad` trigger presence so batch inserts avoid querying `sqlite_master`.
    cjk_index_active: Arc<AtomicBool>,
    /// Total synchronous write transactions executed on the writer thread.
    write_commits: Arc<AtomicU64>,
    /// Subset of `write_commits` originating from `save_draft`.
    draft_commits: Arc<AtomicU64>,
    /// Set to `true` when live restore fails both swap and rollback, leaving the writer slot `None`.
    writer_poisoned: Arc<AtomicBool>,
    /// Set to `true` when cold-boot synchronous `verify_db_integrity` was skipped via a valid
    /// `<db_path>.clean` sidecar sentinel.
    boot_integrity_skipped: bool,
    /// Set to `true` once shutdown or drop begins so deferred background readers exit early.
    shutting_down: Arc<AtomicBool>,
}

impl StorageHandle {
    /// Opens or creates the canonical SQLite WAL database at `db_path` (Schema v1).
    pub fn open(db_path: impl AsRef<Path>) -> BistreResult<Arc<Self>> {
        Self::open_with_sync(db_path.as_ref(), false)
    }

    /// Ephemeral test-only handle using `PRAGMA synchronous = OFF` to skip per-commit `fsync`
    /// on non-durability tests while preserving WAL, Schema v1, FTS5, and FK checks.
    #[doc(hidden)]
    pub fn open_test_ephemeral(db_path: impl AsRef<Path>) -> BistreResult<Arc<Self>> {
        Self::open_with_sync(db_path.as_ref(), true)
    }

    fn open_with_sync(db_path: &Path, fast_test_sync: bool) -> BistreResult<Arc<Self>> {
        let db_path = db_path.to_path_buf();
        let opened = boot_snapshot::open_and_init_writer(&db_path, fast_test_sync)?;
        let read_pool = ReadPool::new(db_path.clone());
        let cjk_active = !opened.fts_stale;
        let writer = WriterLifecycle::Pending {
            conn: opened.conn,
            boot_state: opened.boot_state,
            baseline_meta: (opened.latest_cursor, opened.fts_stale),
        };
        Ok(Arc::new(Self {
            db_path,
            writer: Mutex::new(writer),
            read_pool,
            latest_cursor: Arc::new(AtomicU64::new(opened.latest_cursor)),
            storage_epoch: Arc::new(AtomicU64::new(0)),
            event_ring: Arc::new(harness_recovery::EventReplayRing::default()),
            fts_stale: Arc::new(AtomicBool::new(opened.fts_stale)),
            cjk_index_active: Arc::new(AtomicBool::new(cjk_active)),
            write_commits: Arc::new(AtomicU64::new(0)),
            draft_commits: Arc::new(AtomicU64::new(0)),
            writer_poisoned: Arc::new(AtomicBool::new(false)),
            boot_integrity_skipped: opened.boot_integrity_skipped,
            shutting_down: Arc::new(AtomicBool::new(false)),
        }))
    }

    fn ensure_writer_tx(&self) -> BistreResult<mpsc::SyncSender<WriterMessage>> {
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
            self.db_path.clone(),
            self.read_pool.clone(),
            boot_state,
            baseline_meta,
        )?;
        let cloned = tx.clone();
        *guard = WriterLifecycle::Running { tx, handle };
        Ok(cloned)
    }

    fn running_writer_tx(&self) -> Option<mpsc::SyncSender<WriterMessage>> {
        let guard = lock_or_recover(&self.writer, "writer");
        match &*guard {
            WriterLifecycle::Running { tx, .. } => Some(tx.clone()),
            WriterLifecycle::Pending { .. } | WriterLifecycle::Stopped => None,
        }
    }

    /// Returns `true` when cold-boot skipped synchronous `verify_db_integrity` because a valid
    /// `<db_path>.clean` sidecar sentinel was present and consumed on open.
    #[must_use]
    pub fn boot_integrity_skipped(&self) -> bool {
        self.boot_integrity_skipped
    }

    /// Returns `true` once [`Self::shutdown`] or [`Drop`] has started.
    #[must_use]
    pub fn is_shutting_down(&self) -> bool {
        self.shutting_down.load(Ordering::Acquire)
    }

    /// Reclaims idle SQLite memory without triggering deferred writer pragmas or WAL writes:
    /// drains idle pooled readers and runs `PRAGMA shrink_memory` on the writer connection.
    pub fn reclaim_idle_memory(&self) -> BistreResult<()> {
        self.read_pool.drain_idle();
        if !self.writer_poisoned.load(Ordering::Acquire)
            && !self.is_shutting_down()
            && let Some(writer_tx) = self.running_writer_tx()
        {
            let (reply_tx, reply_rx) = mpsc::sync_channel(1);
            if writer_tx
                .send(WriterMessage::ShrinkMemory { reply: reply_tx })
                .is_ok()
                && let Ok(res) = reply_rx.recv()
            {
                res?;
            }
        }
        Ok(())
    }

    /// Runs full integrity verification on an interruptible pooled read-only connection,
    /// yielding cleanly as [`BackgroundIntegrityOutcome::Cancelled`] if quiesce or shutdown runs.
    pub fn verify_integrity_background(&self) -> BistreResult<BackgroundIntegrityOutcome> {
        if self.is_shutting_down() {
            return Ok(BackgroundIntegrityOutcome::Cancelled);
        }
        let Some(reader) = self.read_pool.try_checkout_interruptible()? else {
            return Ok(BackgroundIntegrityOutcome::Cancelled);
        };
        durability::verify_db_integrity_interruptible(&reader, &self.db_path)
    }

    /// Total synchronous write transactions executed on the single-writer thread since `open`.
    #[doc(hidden)]
    #[must_use]
    pub fn write_commit_count(&self) -> u64 {
        self.write_commits.load(Ordering::Acquire)
    }

    /// Monotonic revision incremented on every committed write except `save_draft`.
    #[must_use]
    pub fn non_draft_revision(&self) -> u64 {
        let total = self.write_commits.load(Ordering::Acquire);
        total.saturating_sub(self.draft_commits.load(Ordering::Acquire))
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
        if self.writer_poisoned.load(Ordering::Acquire) {
            return Err(writer_poisoned_error());
        }
        if self.shutting_down.load(Ordering::Acquire) {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        }
        let (reply_tx, reply_rx) = mpsc::sync_channel(1);
        let poisoned = Arc::clone(&self.writer_poisoned);
        let task: WriteTask = Box::new(move |slot_res| {
            let outcome = match slot_res {
                Ok(slot) => {
                    let outcome = f(slot);
                    if slot.is_none() {
                        poisoned.store(true, Ordering::Release);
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
    fn write<T: Send + 'static, F: FnOnce(&mut Connection) -> BistreResult<T> + Send + 'static>(
        &self,
        f: F,
    ) -> BistreResult<T> {
        let raw = self.write_erased(Box::new(move |conn| Ok(Box::new(f(conn)?) as ErasedValue)))?;
        downcast_erased(raw)
    }

    pub(crate) fn write_erased(&self, f: ConnWriteOp) -> BistreResult<ErasedValue> {
        let db_path = self.db_path.clone();
        let write_commits = Arc::clone(&self.write_commits);
        self.write_conn_slot_erased(Box::new(move |conn_slot| {
            let conn = conn_slot.as_mut().ok_or_else(writer_poisoned_error)?;
            let outcome = f(conn);
            if outcome.is_ok() {
                write_commits.fetch_add(1, Ordering::Release);
            } else if let Err(err) = &outcome {
                maybe_reopen_writer(conn, err, &db_path);
            }
            outcome
        }))
    }

    /// Enqueues a write closure onto the single-writer actor without blocking the caller.
    fn try_write_queued(
        &self,
        label: &'static str,
        f: impl FnOnce(&mut Connection) -> BistreResult<()> + Send + 'static,
    ) -> BistreResult<bool> {
        if self.writer_poisoned.load(Ordering::Acquire) {
            return Err(writer_poisoned_error());
        }
        if self.shutting_down.load(Ordering::Acquire) {
            return Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized));
        }
        let db_path = self.db_path.clone();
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
        health_on(&*self.open_reader()?)
    }

    pub fn db_path(&self) -> &Path {
        &self.db_path
    }

    /// Returns the parent `data_dir` owning this database file, when non-empty.
    pub(crate) fn data_dir(&self) -> Option<&Path> {
        self.db_path.parent().filter(|p| !p.as_os_str().is_empty())
    }

    /// Computes total on-disk bytes consumed by the SQLite DB plus WAL/SHM sidecar files.
    pub fn storage_file_size_bytes(&self) -> u64 {
        let len = |s| std::fs::metadata(append_os_suffix(&self.db_path, s)).map_or(0, |m| m.len());
        u64::saturating_add(len("").saturating_add(len("-wal")), len("-shm"))
    }

    /// Upserts a persistent unsent draft for `thread_id`.
    pub fn save_draft(&self, thread_id: String, text: String) -> BistreResult<DraftRecord> {
        let now = now_unix_ms();
        let draft_commits = Arc::clone(&self.draft_commits);
        self.write(move |conn| {
            thread_repo::exec_cached(
                conn,
                "INSERT INTO drafts (thread_id, text, updated_at_ms) VALUES (?1, ?2, ?3) ON CONFLICT(thread_id) DO UPDATE SET text = excluded.text, updated_at_ms = excluded.updated_at_ms",
                params![thread_id, text, now],
            )?;
            draft_commits.fetch_add(1, Ordering::Release);
            Ok(DraftRecord {
                thread_id,
                text,
                updated_at_ms: now,
            })
        })
    }

    /// Loads the persisted unsent draft for `thread_id`, if present.
    pub fn load_draft(&self, thread_id: &str) -> BistreResult<Option<DraftRecord>> {
        load_draft_on(&*self.open_reader()?, thread_id)
    }

    /// Loads persisted application settings from `kv_meta`, returning defaults when absent.
    pub fn load_settings(&self) -> BistreResult<AppSettings> {
        load_settings_on(&*self.open_reader()?)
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
        let val = get_kv_meta_on(&*self.open_reader()?, key)?;
        Ok(val.map(|v| rewrite_relocatable_kv(key, v, self.data_dir(), false)))
    }

    /// Writes an arbitrary JSON/text metadata value into `kv_meta`.
    pub fn set_kv_meta(&self, key: String, value: String) -> BistreResult<()> {
        if key.trim().is_empty() {
            return Err(BistreError::new(DiagnosticKey::InvalidInput));
        }
        let stored = rewrite_relocatable_kv(&key, value, self.data_dir(), true);
        let fts_stale_val = (key == "search.fts_stale").then_some(stored == "1");
        self.write(move |conn| upsert_kv_meta_on(conn, &key, &stored))?;
        if let Some(stale) = fts_stale_val {
            self.fts_stale.store(stale, Ordering::Release);
        }
        Ok(())
    }

    /// Deletes a key from `kv_meta`.
    pub fn delete_kv_meta(&self, key: String) -> BistreResult<()> {
        let clear_fts_stale = key == "search.fts_stale";
        self.write(move |conn| boot_snapshot::delete_kv_meta_on(conn, &key))?;
        if clear_fts_stale {
            self.fts_stale.store(false, Ordering::Release);
        }
        Ok(())
    }

    /// Drains pooled readers and the single-writer actor, truncates the WAL file, and writes
    /// the private `<db_path>.clean` sidecar sentinel on success.
    pub fn shutdown(&self) -> BistreResult<CheckpointStats> {
        self.shutdown_with_clean_marker(true)
    }

    /// Drains pooled readers and the single-writer actor, truncates the WAL file, and writes
    /// `<db_path>.clean` only when `mark_clean` is `true` and the WAL checkpoint succeeds.
    pub fn shutdown_with_clean_marker(&self, mark_clean: bool) -> BistreResult<CheckpointStats> {
        self.shutting_down.store(true, Ordering::Release);
        let _quiesce = self.read_pool.quiesce();
        self.read_pool.drain_idle();
        let state = std::mem::replace(
            &mut *lock_or_recover(&self.writer, "writer"),
            WriterLifecycle::Stopped,
        );
        match state {
            WriterLifecycle::Running { tx, handle } => {
                let checkpoint_stats = send_shutdown(&tx, mark_clean).recv().unwrap_or_else(|_| {
                    Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized))
                });
                join_writer(handle);
                checkpoint_stats
            }
            WriterLifecycle::Pending {
                conn,
                boot_state,
                baseline_meta,
            } => {
                let has_written = boot_state == boot_snapshot::WriterBootState::DirtyReady;
                match conn {
                    Some(c) => shutdown_writer_conn(
                        &c,
                        &self.db_path,
                        &self.read_pool,
                        has_written,
                        mark_clean,
                        baseline_meta,
                    ),
                    None => shutdown_unopened_writer(
                        &self.db_path,
                        &self.read_pool,
                        mark_clean,
                        baseline_meta,
                    ),
                }
            }
            WriterLifecycle::Stopped => Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized)),
        }
    }
}

fn send_shutdown(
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

impl Drop for StorageHandle {
    fn drop(&mut self) {
        self.shutting_down.store(true, Ordering::Release);
        self.event_ring.clear();
        self.read_pool.drain_idle();
        let state = std::mem::replace(
            &mut *lock_or_recover(&self.writer, "writer"),
            WriterLifecycle::Stopped,
        );
        if let WriterLifecycle::Running { tx, handle } = state {
            let _reply_rx = send_shutdown(&tx, false);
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

fn clean_opt_string(opt: Option<String>) -> Option<String> {
    opt.map(|s| s.trim().to_owned()).filter(|s| !s.is_empty())
}

pub(crate) type ErasedValue = Box<dyn std::any::Any + Send>;
type ConnSlotOp = Box<dyn FnOnce(&mut Option<Connection>) -> BistreResult<ErasedValue> + Send>;
pub(crate) type ConnWriteOp = Box<dyn FnOnce(&mut Connection) -> BistreResult<ErasedValue> + Send>;

#[cold]
#[inline(never)]
fn writer_downcast_error() -> BistreError {
    BistreError::with_detail(DiagnosticKey::StorageIoError, "storage_writer_downcast")
}

pub(crate) fn downcast_erased<T: Send + 'static>(raw: ErasedValue) -> BistreResult<T> {
    raw.downcast::<T>()
        .map(|boxed| *boxed)
        .map_err(|_| writer_downcast_error())
}

pub(crate) fn run_tx_mut_erased(
    conn: &mut Connection,
    op: &mut dyn FnMut(&rusqlite::Transaction<'_>) -> BistreResult<ErasedValue>,
) -> BistreResult<ErasedValue> {
    let tx = immediate_tx(conn)?;
    let out = op(&tx)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(out)
}

pub(crate) fn run_tx<T>(
    conn: &mut Connection,
    op: impl FnOnce(&rusqlite::Transaction<'_>) -> BistreResult<T>,
) -> BistreResult<T> {
    let tx = immediate_tx(conn)?;
    let out = op(&tx)?;
    tx.commit().map_err(map_sqlite_err)?;
    Ok(out)
}

pub(crate) fn query_all<T, P: rusqlite::Params>(
    conn: &Connection,
    sql: &str,
    p: P,
    f: impl FnMut(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
) -> BistreResult<Vec<T>> {
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_map(p, f)
        .map_err(map_sqlite_err)?
        .collect::<Result<Vec<_>, _>>()
        .map_err(map_sqlite_err)
}

pub(crate) fn query_opt<
    T,
    P: rusqlite::Params,
    F: FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
>(
    conn: &Connection,
    sql: &str,
    p: P,
    f: F,
) -> BistreResult<Option<T>> {
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_row(p, f)
        .optional()
        .map_err(map_sqlite_err)
}

pub(crate) fn query_one<
    T,
    P: rusqlite::Params,
    F: FnOnce(&rusqlite::Row<'_>) -> rusqlite::Result<T>,
>(
    conn: &Connection,
    sql: &str,
    p: P,
    f: F,
) -> BistreResult<T> {
    conn.prepare_cached(sql)
        .map_err(map_sqlite_err)?
        .query_row(p, f)
        .map_err(map_sqlite_err)
}

fn opt_i64_to_u32(val: Option<i64>) -> Option<u32> {
    match u32::try_from(val?) {
        Ok(n) => Some(n),
        Err(_) => None,
    }
}

fn map_thread_row(row: &rusqlite::Row<'_>) -> rusqlite::Result<ThreadSummary> {
    Ok(ThreadSummary {
        id: row.get(0)?,
        workspace_id: row.get(1)?,
        title: row.get(2)?,
        mode: ThreadMode::parse(&row.get::<_, String>(3)?),
        topic: row.get(4)?,
        assistant_id: row.get(5)?,
        is_pinned: row.get::<_, i64>(6)? != 0,
        active_head_node_id: row.get(7)?,
        provider_id_override: row.get(8)?,
        model_id_override: row.get(9)?,
        system_prompt_override: row.get(10)?,
        temperature_milli: opt_i64_to_u32(row.get(11)?),
        max_output_tokens: opt_i64_to_u32(row.get(12)?),
        top_p_milli: opt_i64_to_u32(row.get(13)?),
        created_at_ms: row.get(14)?,
        updated_at_ms: row.get(15)?,
    })
}

fn now_unix_ms() -> i64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map_or(0, |d| i64::try_from(d.as_millis()).unwrap_or(i64::MAX))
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
fn join_writer(handle: JoinHandle<()>) {
    if handle.join().is_err() {
        tracing::error!("storage writer thread panicked");
    }
}
