//! Local-first canonical SQLite WAL + FTS5 storage layer (Schema v1).
//!
//! Architecture invariants:
//! - Dedicated single-writer actor thread behind a bounded `SyncSender` (zero write-write `SQLITE_BUSY`).
//! - Bounded persistent read-only connection pool (2..=4 readers) with `prepare_cached` and an
//!   explicit quiesce hook so `wal_checkpoint(TRUNCATE)` never stalls with `busy = 1`.
//! - Single unified scrubbable Schema v1 (`PRAGMA user_version = 1`) with `nodes` + `dag_edges` +
//!   `dag_refs` + `todo_items`, FTS5 `pgsz = 4096` on `nodes_fts`/`nodes_fts_cjk`, and
//!   `secure-delete = 1` on `memory_entries_fts`/`memory_entries_fts_cjk`.
//! - Explicit `SQLITE_FULL` translation to `DiagnosticKey::StorageDiskFull`.

mod assistant_repo;
mod batch_import;
mod bg_tasks;
mod boot_snapshot;
mod boot_snapshot_query;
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
mod query_util;
mod read_pool;
mod remote_deletions;
mod schema;
mod scoped_search;
pub mod search;
mod steering_repo;
mod subagent_repo;
#[cfg(any(test, feature = "test-support"))]
#[path = "tests/test_support_helpers.rs"]
mod test_support_helpers;
#[cfg(test)]
mod tests;
#[cfg(any(test, feature = "test-support"))]
pub use test_support_helpers::{WriterLifecycleState, build_legacy_schema_fixture};
mod thread_batch_repo;
mod thread_commit;
mod thread_nodes_repo;
mod thread_queries;
mod thread_repo;
mod thread_snapshot;
mod todo_repo;
mod tool_commit;
mod tool_intents;
pub mod wal_maintenance;
mod wallet_breakdown_repo;
mod wallet_repo;
mod writer;

pub use boot_snapshot::BOOT_THREADS_PAGE_SIZE;
pub(crate) use boot_snapshot::set_kv_meta_on as upsert_kv_meta_on;
use boot_snapshot::{get_kv_meta_on, health_on, load_draft_on, load_settings_on};
use catalog_repo::normalize_topic;
pub(crate) use durability::immediate_tx;
#[cfg(test)]
use durability::{StorageErrorKind, classify_storage_error};
use durability::{append_os_suffix, map_sqlite_err};
use maintenance::backup;
#[cfg(test)]
use maintenance::restore;
pub use maintenance::{ExportBranchScope, ThreadExportOptions};
pub(crate) use query_util::{
    ErasedValue, clamp_settings, clean_opt_string, downcast_erased, map_thread_row, now_unix_ms,
    opt_i64_to_u32, query_all, query_one, query_opt, run_tx, run_tx_mut_erased,
};
use read_pool::{PooledReader, ReadPool};
pub(crate) use writer::{WriterLifecycle, WriterMessage, writer_poisoned_error};

use std::path::Path;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, mpsc};

use bistre_protocol::{
    AppSettings, AssistantPatch, AssistantRecord, BistreError, BistreResult, DiagnosticKey,
    DraftRecord, MoneyMicros, NodeRecord, NodeRole, ProviderDialect, ProviderPatch,
    ProviderProfile, ThreadMode, ThreadPatch, ThreadSummary, lock_or_recover,
    rewrite_relocatable_kv,
};
use rusqlite::{Connection, params};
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

/// Deepest branch [`StorageHandle::list_branch`] walks (a guard against cycles).
pub const MAX_BRANCH_DEPTH: i64 = 100_000;

/// Lock-free atomic counters, flags, and replay ring shared between `StorageHandle` and writer tasks.
#[derive(Debug)]
pub(crate) struct StorageSharedState {
    /// Monotonic latest `engine_events_log.cursor` maintained in memory for O(1) lookups.
    pub(crate) latest_cursor: AtomicU64,
    /// Monotonic counter incremented on every live database swap (`commit_staged_restore`).
    pub(crate) storage_epoch: AtomicU64,
    /// Seqlock sequence counter guarding `(storage_epoch, latest_cursor)` updates during restore.
    /// Even when quiescent; odd while `commit_staged_restore` updates epoch and seed cursor.
    pub(crate) restore_seq: AtomicU64,
    /// Bounded full-event ring buffer for lossless reconnect replay.
    pub(crate) event_ring: harness_recovery::EventReplayRing,
    /// Cached `search.fts_stale` flag so `search_nodes` avoids a `kv_meta` lookup per query.
    pub(crate) fts_stale: AtomicBool,
    /// Cached `nodes_cjk_ad` trigger presence so batch inserts avoid querying `sqlite_master`.
    pub(crate) cjk_index_active: AtomicBool,
    /// Total synchronous write transactions executed on the writer thread.
    pub(crate) write_commits: AtomicU64,
    /// Subset of `write_commits` originating from `save_draft`.
    pub(crate) draft_commits: AtomicU64,
    /// Set to `true` when live restore fails both swap and rollback, leaving the writer slot `None`.
    pub(crate) writer_poisoned: AtomicBool,
    /// Set to `true` once shutdown or drop begins so deferred background readers exit early.
    pub(crate) shutting_down: AtomicBool,
    /// Monotonic count of synchronous writer tasks enqueued onto the writer actor (test-only).
    #[cfg(test)]
    pub(crate) enqueued_writes: AtomicU64,
}

impl StorageSharedState {
    fn new(latest_cursor: u64, fts_stale: bool, cjk_index_active: bool) -> Self {
        Self {
            latest_cursor: AtomicU64::new(latest_cursor),
            storage_epoch: AtomicU64::new(0),
            restore_seq: AtomicU64::new(0),
            event_ring: harness_recovery::EventReplayRing::default(),
            fts_stale: AtomicBool::new(fts_stale),
            cjk_index_active: AtomicBool::new(cjk_index_active),
            write_commits: AtomicU64::new(0),
            draft_commits: AtomicU64::new(0),
            writer_poisoned: AtomicBool::new(false),
            shutting_down: AtomicBool::new(false),
            #[cfg(test)]
            enqueued_writes: AtomicU64::new(0),
        }
    }
}

/// Thread-safe handle to the local Bistre SQLite WAL database.
#[derive(Debug)]
pub struct StorageHandle {
    db_path: Arc<Path>,
    writer: Mutex<WriterLifecycle>,
    read_pool: ReadPool,
    /// Consolidated lock-free counters, flags, and replay ring in a single `Arc` allocation.
    shared: Arc<StorageSharedState>,
    /// Set to `true` when cold-boot synchronous `verify_db_integrity` was skipped via a valid
    /// `<db_path>.clean` sidecar sentinel.
    boot_integrity_skipped: bool,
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
        let opened = boot_snapshot::open_and_init_writer(db_path, fast_test_sync)?;
        let db_path: Arc<Path> = Arc::from(db_path);
        let read_pool = ReadPool::new(Arc::clone(&db_path));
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
            shared: Arc::new(StorageSharedState::new(
                opened.latest_cursor,
                opened.fts_stale,
                cjk_active,
            )),
            boot_integrity_skipped: opened.boot_integrity_skipped,
        }))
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
        self.shared.shutting_down.load(Ordering::Acquire)
    }

    /// Reclaims idle SQLite memory without triggering deferred writer pragmas or WAL writes:
    /// drains idle pooled readers, closes the writer connection and exits the writer thread back
    /// to [`WriterLifecycle::Pending`], and releases process-wide SQLite cached pages.
    pub fn reclaim_idle_memory(&self) -> BistreResult<()> {
        self.read_pool.drain_idle();
        let mut result = Ok(());
        if !self.shared.writer_poisoned.load(Ordering::Acquire) && !self.is_shutting_down() {
            let mut guard = lock_or_recover(&self.writer, "writer");
            match std::mem::replace(&mut *guard, WriterLifecycle::Stopped) {
                WriterLifecycle::Running { tx, handle } => {
                    let (reply_tx, reply_rx) = mpsc::sync_channel(1);
                    let (boot_state, baseline_meta) = if tx
                        .send(WriterMessage::EvictAndExit { reply: reply_tx })
                        .is_ok()
                        && let Ok((outcome, has_written, meta)) = reply_rx.recv()
                    {
                        result = outcome;
                        let next_state = if has_written {
                            boot_snapshot::WriterBootState::DirtyReady
                        } else {
                            boot_snapshot::WriterBootState::CleanDeferred
                        };
                        (next_state, meta)
                    } else {
                        (
                            boot_snapshot::WriterBootState::DirtyReady,
                            (
                                self.shared.latest_cursor.load(Ordering::Acquire),
                                self.shared.fts_stale.load(Ordering::Acquire),
                            ),
                        )
                    };
                    writer::join_writer(handle);
                    *guard = WriterLifecycle::Pending {
                        conn: None,
                        boot_state,
                        baseline_meta,
                    };
                }
                WriterLifecycle::Pending {
                    mut conn,
                    boot_state,
                    baseline_meta,
                } => {
                    if conn.is_some() {
                        let mut deferred_open = false;
                        let mut deferred_pragmas =
                            boot_state == boot_snapshot::WriterBootState::CleanDeferred;
                        result = writer::shrink_and_evict_writer(
                            &mut conn,
                            &self.db_path,
                            &mut deferred_open,
                            &mut deferred_pragmas,
                        );
                    }
                    *guard = WriterLifecycle::Pending {
                        conn: None,
                        boot_state,
                        baseline_meta,
                    };
                }
                WriterLifecycle::Stopped => {}
            }
        }
        durability::release_sqlite_memory();
        result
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
        self.shared.write_commits.load(Ordering::Acquire)
    }

    /// Monotonic revision incremented on every committed write except `save_draft`.
    #[must_use]
    pub fn non_draft_revision(&self) -> u64 {
        let total = self.shared.write_commits.load(Ordering::Acquire);
        total.saturating_sub(self.shared.draft_commits.load(Ordering::Acquire))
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
        let shared = Arc::clone(&self.shared);
        self.write(move |conn| {
            thread_repo::exec_cached(
                conn,
                "INSERT INTO drafts (thread_id, text, updated_at_ms) VALUES (?1, ?2, ?3) ON CONFLICT(thread_id) DO UPDATE SET text = excluded.text, updated_at_ms = excluded.updated_at_ms",
                params![thread_id, text, now],
            )?;
            shared.draft_commits.fetch_add(1, Ordering::Release);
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
            self.shared.fts_stale.store(stale, Ordering::Release);
        }
        Ok(())
    }

    /// Deletes a key from `kv_meta`.
    pub fn delete_kv_meta(&self, key: String) -> BistreResult<()> {
        let clear_fts_stale = key == "search.fts_stale";
        self.write(move |conn| boot_snapshot::delete_kv_meta_on(conn, &key))?;
        if clear_fts_stale {
            self.shared.fts_stale.store(false, Ordering::Release);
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
        self.shared.shutting_down.store(true, Ordering::Release);
        let _quiesce = self.read_pool.quiesce();
        self.read_pool.drain_idle();
        let state = std::mem::replace(
            &mut *lock_or_recover(&self.writer, "writer"),
            WriterLifecycle::Stopped,
        );
        match state {
            WriterLifecycle::Running { tx, handle } => {
                let checkpoint_stats = writer::send_shutdown(&tx, mark_clean)
                    .recv()
                    .unwrap_or_else(|_| {
                        Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized))
                    });
                writer::join_writer(handle);
                checkpoint_stats
            }
            WriterLifecycle::Pending {
                conn,
                boot_state,
                baseline_meta,
            } => {
                let has_written = boot_state == boot_snapshot::WriterBootState::DirtyReady;
                match conn {
                    Some(c) => writer::shutdown_writer_conn(
                        &c,
                        &self.db_path,
                        &self.read_pool,
                        has_written,
                        mark_clean,
                        baseline_meta,
                    ),
                    None => writer::shutdown_unopened_writer(
                        &self.db_path,
                        &self.read_pool,
                        has_written,
                        mark_clean,
                        baseline_meta,
                    ),
                }
            }
            WriterLifecycle::Stopped => Err(BistreError::new(DiagnosticKey::RuntimeNotInitialized)),
        }
    }
}

impl Drop for StorageHandle {
    fn drop(&mut self) {
        self.shared.shutting_down.store(true, Ordering::Release);
        self.shared.event_ring.clear();
        self.read_pool.drain_idle();
        let state = std::mem::replace(
            &mut *lock_or_recover(&self.writer, "writer"),
            WriterLifecycle::Stopped,
        );
        if let WriterLifecycle::Running { tx, handle } = state {
            let _reply_rx = writer::send_shutdown(&tx, false);
            writer::join_writer(handle);
        }
    }
}
