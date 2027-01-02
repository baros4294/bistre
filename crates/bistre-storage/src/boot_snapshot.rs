//! Single-snapshot cold-start state loader (`load_boot_snapshot`) and shared connection-level
//! read/open helpers reused across `StorageHandle` methods.

use std::collections::BTreeMap;
use std::path::Path;

use bistre_protocol::{
    AppHealthSnapshot, AppSettings, BistreError, BistreResult, BootSnapshot, DefaultModelsPrefs,
    DiagnosticKey, DraftRecord, RenderProjection, RenderProjectionInput, RenderProjectionRequest,
    RenderRowKind, ThreadGoal, UiPrefsRecord, encode_display_frame, project_markdown_display_frame,
    project_thread_render_rows,
};
use rusqlite::Connection;

use crate::boot_snapshot_query::{BatchedBootRaw, query_boot_snapshot_batched_on};
use crate::durability::{
    consume_clean_shutdown_sentinel, enable_fts5_secure_delete, harden_sqlite_sidecars,
    open_configured_writer_clean, open_configured_writer_with_sync,
};
use crate::node_lookup::{SnapshotConn, align_turn_boundary_on, load_active_branch_folds_on};
use crate::schema::{ensure_default_asst_if_empty, seed_builtin_providers_once};
use crate::wallet_repo::thread_spend_micros_on;
use crate::{KV_APP_SETTINGS_KEY, StorageHandle, StorageHealth};

pub(crate) const KV_DEFAULT_MODELS_KEY: &str = "settings.default_models";

/// Bounds synchronous boot Markdown pre-projection to the visible viewport tail;
/// older rows project lazily when scrolled into view.
const MAX_BOOT_PREPROJECT_ROWS: usize = 8;
const MAX_BOOT_PREPROJECT_BYTES: usize = 32_768;

pub(crate) fn boot_card_flags_from_ui_prefs(ui_prefs: &UiPrefsRecord) -> (bool, bool) {
    let show_cards = ui_prefs.chat_density != "compact";
    (show_cards, show_cards)
}

fn decode_boot_excluded_ids(raw: Option<&str>) -> Vec<String> {
    let Some(raw) = raw else {
        return Vec::new();
    };
    match serde_json::from_str::<Vec<String>>(raw) {
        Ok(ids) => ids,
        Err(err) => {
            tracing::warn!(error = %err, "malformed thread_excluded json ignored in boot_snapshot");
            Vec::new()
        }
    }
}

fn preproject_boot_display_frames(proj: &mut RenderProjection) -> BistreResult<()> {
    let mut projected = 0usize;
    for row in proj.rows.iter_mut().rev() {
        if projected >= MAX_BOOT_PREPROJECT_ROWS {
            break;
        }
        let is_markdown_row = matches!(
            row.kind,
            RenderRowKind::AssistantTurn
                | RenderRowKind::UserMessage
                | RenderRowKind::CompactionSummary
                | RenderRowKind::PlanApproval
        );
        if !is_markdown_row || row.body.is_empty() || row.body.len() > MAX_BOOT_PREPROJECT_BYTES {
            continue;
        }
        let frame = project_markdown_display_frame(&row.body, false);
        row.display_frame_bin = Some(encode_display_frame(&frame)?);
        projected += 1;
    }
    Ok(())
}

struct BootProjectionWork {
    tid: String,
    node_window_limit: usize,
    nodes: Vec<bistre_protocol::NodeRecord>,
    branch_folds: Vec<bistre_protocol::DagNode>,
    excluded: Vec<String>,
    has_earlier: bool,
}

fn hydrate_boot_active_thread_in_tx(
    conn: SnapshotConn<'_>,
    snap: &mut BootSnapshot,
    tid: String,
    node_window_limit: usize,
    raw: BatchedBootRaw,
) -> BistreResult<BootProjectionWork> {
    let mut nodes = raw.active_nodes;
    let mut has_earlier = raw.active_has_earlier;
    let needs_turn_align = has_earlier
        && raw
            .active_probe_node
            .as_ref()
            .is_none_or(crate::node_lookup::is_mid_turn_predecessor);
    if needs_turn_align {
        align_turn_boundary_on(&conn, &tid, &mut nodes, &mut has_earlier)?;
    }
    let branch_folds = if raw.active_has_branch_folds {
        load_active_branch_folds_on(conn, &tid, None, &nodes)?
    } else {
        Vec::new()
    };
    if has_earlier {
        snap.active_thread_spend_micros = Some(thread_spend_micros_on(&conn, &tid)?.as_micros());
    }
    snap.active_history_rev = raw.active_history_rev;
    snap.active_draft = raw.active_draft;
    let kv = raw.active_kv;
    let excluded = decode_boot_excluded_ids(kv.excluded_json.as_deref());
    snap.active_context_start_pin = kv.context_start_pin;
    snap.active_pinned_node_ids = kv.pinned_node_ids;
    snap.active_reply_prefill = kv.reply_prefill;
    snap.active_spend_limit_micros = kv.spend_limit_micros;
    snap.active_persistent_override = kv.persistent_override;
    snap.active_goal = ThreadGoal::decode_json(kv.goal_json.as_deref())?;
    snap.active_has_earlier_nodes = has_earlier;
    Ok(BootProjectionWork {
        tid,
        node_window_limit,
        nodes,
        branch_folds,
        excluded,
        has_earlier,
    })
}

fn finish_boot_projection(snap: &mut BootSnapshot, work: BootProjectionWork) -> BistreResult<()> {
    let (show_thinking_cards, show_tool_cards) = boot_card_flags_from_ui_prefs(&snap.ui_prefs);
    #[expect(
        clippy::cast_possible_truncation,
        reason = "node_window_limit is clamped to u32::MAX before cast"
    )]
    let proj_limit = work.node_window_limit.min(u32::MAX as usize) as u32;
    let req = RenderProjectionRequest {
        thread_id: work.tid,
        selected_children: BTreeMap::new(),
        show_thinking_cards,
        show_tool_cards,
        is_streaming: false,
        streaming_text: None,
        streaming_thinking: None,
        before_node_id: None,
        from_node_id: None,
        limit: Some(proj_limit),
    };
    let input = RenderProjectionInput {
        request: &req,
        nodes: &work.nodes,
        branch_folds: &work.branch_folds,
        excluded_node_ids: &work.excluded,
        pinned_context_node_id: snap.active_context_start_pin.as_deref(),
        pinned_reply_ids: &snap.active_pinned_node_ids,
        has_earlier: work.has_earlier,
    };
    let mut projection = project_thread_render_rows(&input);
    preproject_boot_display_frames(&mut projection)?;
    snap.active_render_projection = Some(projection);
    snap.active_excluded_node_ids = work.excluded;
    Ok(())
}

impl StorageHandle {
    /// Loads the boot state in ONE pooled reader + ONE `BEGIN DEFERRED` snapshot, releasing
    /// the SQLite read lock before CPU-bound render projection and Markdown pre-projection.
    pub fn load_boot_snapshot(&self, node_window_limit: usize) -> BistreResult<BootSnapshot> {
        let (mut snap, work) =
            crate::node_lookup::with_deferred_snapshot(self, "boot_snapshot", |snap| {
                load_boot_snapshot_raw_in_tx(snap, node_window_limit)
            })?;
        if let Some(work) = work {
            finish_boot_projection(&mut snap, work)?;
        }
        Ok(snap)
    }
}

/// Initial sidebar thread page hydrated in `boot_snapshot`; older threads load lazily on scroll/search.
pub const BOOT_THREADS_PAGE_SIZE: usize = 20;

fn load_boot_snapshot_raw_in_tx(
    conn: SnapshotConn<'_>,
    node_window_limit: usize,
) -> BistreResult<(BootSnapshot, Option<BootProjectionWork>)> {
    let mut raw = query_boot_snapshot_batched_on(&conn, node_window_limit)?;
    let threads = std::mem::take(&mut raw.threads);
    let boot_thread_count =
        u64::try_from(threads.len()).unwrap_or(0) + u64::from(raw.has_more_threads);
    let ui_prefs = UiPrefsRecord::from_json(raw.ui_prefs_raw.as_deref());
    let default_models = DefaultModelsPrefs::from_json(raw.default_models_raw.as_deref());
    let settings = decode_app_settings(raw.settings_raw.as_deref())?;
    let mut snap = BootSnapshot {
        health: AppHealthSnapshot {
            core_version: String::new(),
            schema_version: raw.health.schema_version,
            wal_mode_active: raw.health.wal_mode_active,
            thread_count: boot_thread_count,
            node_count: 0,
            active_runs: 0,
            status_key: DiagnosticKey::Ok,
            vault_state: bistre_protocol::VaultState::Unlocked,
            vault_detail: None,
        },
        settings,
        providers: std::mem::take(&mut raw.providers),
        assistants: std::mem::take(&mut raw.assistants),
        active_thread_id: threads.first().map(|t| t.id.clone()),
        threads,
        ui_prefs,
        default_models,
        active_nodes: Vec::new(),
        active_has_earlier_nodes: false,
        active_thread_spend_micros: None,
        active_pending_steering: Vec::new(),
        active_context_start_pin: None,
        active_checkpoints: Vec::new(),
        active_draft: None,
        active_render_projection: None,
        active_history_rev: 0,
        active_pinned_node_ids: Vec::new(),
        active_pinned_nodes: Vec::new(),
        active_reply_prefill: None,
        active_spend_limit_micros: None,
        active_excluded_node_ids: Vec::new(),
        active_persistent_override: None,
        active_todos: Vec::new(),
        active_background_tasks: Vec::new(),
        active_goal: None,
        event_cursor: i64::try_from(raw.latest_cursor).unwrap_or(i64::MAX),
    };
    let work = if let Some(tid) = snap.active_thread_id.clone() {
        Some(hydrate_boot_active_thread_in_tx(
            conn,
            &mut snap,
            tid,
            node_window_limit,
            raw,
        )?)
    } else {
        None
    };
    Ok((snap, work))
}

pub(crate) fn health_cursor_on(conn: &Connection) -> BistreResult<(StorageHealth, u64)> {
    const SQL: &str = "SELECT \
        (SELECT user_version FROM pragma_user_version), \
        (SELECT journal_mode FROM pragma_journal_mode), \
        (SELECT COUNT(*) FROM threads), \
        (SELECT COUNT(*) FROM nodes), \
        COALESCE((SELECT MAX(cursor) FROM engine_events_log), 0)";
    let (schema_version, journal_mode, thread_count, node_count, latest_cursor): (
        u32,
        String,
        i64,
        i64,
        i64,
    ) = crate::query_one(conn, SQL, [], |row| {
        Ok((
            row.get(0)?,
            row.get(1)?,
            row.get(2)?,
            row.get(3)?,
            row.get(4)?,
        ))
    })?;
    Ok((
        StorageHealth {
            schema_version,
            wal_mode_active: journal_mode.eq_ignore_ascii_case("wal"),
            thread_count: u64::try_from(thread_count).unwrap_or(0),
            node_count: u64::try_from(node_count).unwrap_or(0),
        },
        u64::try_from(latest_cursor).unwrap_or(0),
    ))
}

pub(crate) fn health_on(conn: &Connection) -> BistreResult<StorageHealth> {
    health_cursor_on(conn).map(|(health, _)| health)
}

pub(crate) fn load_draft_on(
    conn: &Connection,
    thread_id: &str,
) -> BistreResult<Option<DraftRecord>> {
    crate::query_opt(
        conn,
        "SELECT thread_id, text, updated_at_ms FROM drafts WHERE thread_id = ?1",
        [thread_id],
        |row| {
            Ok(DraftRecord {
                thread_id: row.get(0)?,
                text: row.get(1)?,
                updated_at_ms: row.get(2)?,
            })
        },
    )
}

fn decode_app_settings(raw: Option<&str>) -> BistreResult<AppSettings> {
    match raw {
        Some(json) => serde_json::from_str::<AppSettings>(json).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "settings_json_corrupt")
        }),
        None => Ok(AppSettings::default()),
    }
}

pub(crate) fn load_settings_on(conn: &Connection) -> BistreResult<AppSettings> {
    let raw = get_kv_meta_on(conn, KV_APP_SETTINGS_KEY)?;
    decode_app_settings(raw.as_deref())
}

pub(crate) fn get_kv_meta_on(conn: &Connection, key: &str) -> BistreResult<Option<String>> {
    crate::query_opt(
        conn,
        "SELECT value FROM kv_meta WHERE key = ?1",
        [key],
        |r| r.get(0),
    )
}

pub(crate) fn set_kv_meta_on(conn: &Connection, key: &str, value: &str) -> BistreResult<()> {
    crate::thread_repo::exec_cached(
        conn,
        "INSERT OR REPLACE INTO kv_meta (key, value) VALUES (?1, ?2)",
        [key, value],
    )
    .map(|_| ())
}

pub(crate) fn delete_kv_meta_on(conn: &Connection, key: &str) -> BistreResult<()> {
    crate::thread_repo::exec_cached(conn, "DELETE FROM kv_meta WHERE key = ?1", [key]).map(|_| ())
}

pub(crate) fn delete_thread_kv_meta_batched(
    tx: &rusqlite::Transaction<'_>,
    thread_id: &str,
) -> BistreResult<()> {
    let keys = crate::thread_repo::THREAD_KV_PREFIXES.map(|prefix| format!("{prefix}{thread_id}"));
    crate::thread_repo::exec_cached(
        tx,
        "DELETE FROM kv_meta WHERE key IN (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
        rusqlite::params_from_iter(&keys),
    )
    .map(|_| ())
}

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub(crate) enum WriterBootState {
    CleanDeferred,
    CleanReady,
    DirtyReady,
}

pub(crate) struct OpenedWriter {
    pub(crate) conn: Option<Connection>,
    pub(crate) fts_stale: bool,
    pub(crate) latest_cursor: u64,
    pub(crate) boot_integrity_skipped: bool,
    pub(crate) boot_state: WriterBootState,
}

pub(crate) fn load_boot_readonly_meta(conn: &Connection) -> BistreResult<(bool, u64)> {
    const SQL: &str = "SELECT \
        COALESCE((SELECT value FROM kv_meta WHERE key = 'search.fts_stale'), ''), \
        COALESCE((SELECT MAX(cursor) FROM engine_events_log), 0)";
    let (fts_stale_raw, cursor_raw): (String, i64) =
        crate::query_one(conn, SQL, [], |row| Ok((row.get(0)?, row.get(1)?)))?;
    Ok((fts_stale_raw == "1", u64::try_from(cursor_raw).unwrap_or(0)))
}

fn load_boot_meta_rebuild_fts(conn: &mut Connection) -> BistreResult<(bool, u64, bool)> {
    let (stale_flag, cursor) = load_boot_readonly_meta(conn)?;
    let stale = if stale_flag {
        crate::search::rebuild_stale_search_index(conn)
    } else {
        false
    };
    Ok((stale, cursor, stale_flag))
}

/// Opens the canonical writer connection, initializes Schema v1 if new, consumes any prior
/// `<db_path>.clean` sidecar sentinel before returning, and gates synchronous integrity
/// verification on that sentinel.
pub(crate) fn open_init_writer(db_path: &Path, fast_sync: bool) -> BistreResult<OpenedWriter> {
    let clean_sentinel = consume_clean_shutdown_sentinel(db_path);
    if !fast_sync
        && let Some(sentinel) = clean_sentinel
        && sentinel.wal_mode
        && sentinel.user_version == crate::CURRENT_SCHEMA_VERSION
    {
        if !sentinel.fts_stale {
            return Ok(OpenedWriter {
                conn: None,
                fts_stale: false,
                latest_cursor: sentinel.latest_cursor,
                boot_integrity_skipped: true,
                boot_state: WriterBootState::CleanDeferred,
            });
        }
        let mut conn = open_configured_writer_clean(db_path)?;
        crate::durability::apply_deferred_writer_pragmas(&conn)?;
        let fts_stale = crate::search::rebuild_stale_search_index(&mut conn);
        return Ok(OpenedWriter {
            conn: Some(conn),
            fts_stale,
            latest_cursor: sentinel.latest_cursor,
            boot_integrity_skipped: true,
            boot_state: WriterBootState::DirtyReady,
        });
    }
    let clean_shutdown = clean_sentinel.is_some();
    let is_fresh_file = std::fs::metadata(db_path).map_or(true, |m| m.len() == 0);
    let mut conn = if is_fresh_file {
        crate::durability::open_fresh_writer_pre_wal(db_path)?
    } else {
        open_configured_writer_with_sync(db_path, true, fast_sync)?
    };
    let outcome = crate::schema::run_migrations(&mut conn, db_path, false)?;
    if is_fresh_file {
        crate::durability::finalize_fresh_writer_wal(&conn, fast_sync)?;
    }
    let (fts_stale, latest_cursor, boot_integrity_skipped, boot_state) = match outcome {
        crate::schema::MigrationOutcome::FreshSeeded => {
            harden_sqlite_sidecars(db_path);
            (false, 0, false, WriterBootState::DirtyReady)
        }
        crate::schema::MigrationOutcome::MigratedNonEmpty => {
            if get_kv_meta_on(&conn, crate::KV_PROVIDERS_SEEDED_KEY)?.is_none() {
                crate::run_tx(&mut conn, |tx| {
                    ensure_default_asst_if_empty(tx)?;
                    seed_builtin_providers_once(tx)?;
                    let _fts_secure_delete = enable_fts5_secure_delete(tx)?;
                    Ok(())
                })?;
            }
            harden_sqlite_sidecars(db_path);
            crate::durability::run_writer_open_optimize(&conn);
            let (stale, cursor, _) = load_boot_meta_rebuild_fts(&mut conn)?;
            (stale, cursor, false, WriterBootState::DirtyReady)
        }
        crate::schema::MigrationOutcome::AlreadyCurrent => {
            let skipped = !fast_sync && clean_shutdown;
            if !fast_sync && !clean_shutdown {
                crate::durability::verify_db_integrity(&conn, db_path)?;
            }
            if !fast_sync {
                crate::durability::run_writer_open_optimize(&conn);
            }
            let (stale, cursor, was_stale) = load_boot_meta_rebuild_fts(&mut conn)?;
            let writer_mode = if was_stale {
                WriterBootState::DirtyReady
            } else {
                WriterBootState::CleanReady
            };
            (stale, cursor, skipped, writer_mode)
        }
    };
    Ok(OpenedWriter {
        conn: Some(conn),
        fts_stale,
        latest_cursor,
        boot_integrity_skipped,
        boot_state,
    })
}
