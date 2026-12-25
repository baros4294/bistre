//! Single-snapshot cold-start state loader (`load_boot_snapshot`) and shared connection-level
//! read helpers reused across `StorageHandle` methods.

use std::path::Path;

use bistre_protocol::{
    AppHealthSnapshot, AppSettings, BistreError, BistreResult, BootSnapshot, DiagnosticKey,
    DraftRecord,
};
use rusqlite::Connection;

use crate::catalog_repo::{list_assistants_on, list_providers_on};
use crate::durability::{FtsSecureDeleteStatus, enable_fts5_secure_delete, map_sqlite_err};
use crate::maintenance::fts_repair::FtsRepairContext;
use crate::schema::{
    ensure_default_assistant_if_empty, ensure_default_workspace, seed_builtin_providers_once,
};
use crate::schema_v23::pending_steering_on;
use crate::thread_queries::{list_checkpoints_metadata_on, list_nodes_window_on, list_threads_on};
use crate::wallet_repo::thread_spend_micros_on;
use crate::{CURRENT_SCHEMA_VERSION, KV_APP_SETTINGS_KEY, StorageHandle, StorageHealth};

const DEFAULT_BOOT_CHECKPOINT_LIMIT: u32 = 50;
pub(crate) const KV_BOOTSTRAP_VERSION_KEY: &str = "storage.bootstrap_version";

/// Startup metadata fetched in one batched query on `StorageHandle::open`.
pub(crate) struct StartupMeta {
    pub(crate) clean_shutdown: bool,
    pub(crate) last_full_integrity_check_ms: Option<i64>,
    pub(crate) cached_fts_status: Option<FtsSecureDeleteStatus>,
    pub(crate) fts_stale: bool,
    pub(crate) forensic_scrub_pending: bool,
    pub(crate) latest_cursor: u64,
}

impl StorageHandle {
    /// Loads the boot state in ONE pooled reader + ONE `BEGIN DEFERRED` snapshot.
    ///
    /// On mobile targets, releases transient pager memory via `PRAGMA shrink_memory` once the
    /// read snapshot ends so temporary boot pages return to the allocator.
    pub fn load_boot_snapshot(&self, node_window_limit: usize) -> BistreResult<BootSnapshot> {
        crate::node_lookup::with_deferred_snapshot(self, "boot_snapshot", |conn| {
            load_boot_snapshot_in_tx(conn, node_window_limit)
        })
    }
}

fn load_boot_snapshot_in_tx(
    conn: &Connection,
    node_window_limit: usize,
) -> BistreResult<BootSnapshot> {
    let sh = health_on(conn)?;
    let threads = list_threads_on(conn, None)?;
    let ui_prefs_json = match get_kv_meta_on(conn, "settings.ui_prefs")? {
        Some(v) => Some(v),
        None => get_kv_meta_on(conn, "ui.display_prefs")?,
    };
    let mut snap = BootSnapshot {
        health: AppHealthSnapshot {
            core_version: String::new(),
            schema_version: sh.schema_version,
            wal_mode_active: sh.wal_mode_active,
            thread_count: sh.thread_count,
            node_count: sh.node_count,
            active_runs: 0,
            status_key: DiagnosticKey::Ok,
            vault_state: bistre_protocol::VaultState::Unlocked,
            vault_detail: None,
        },
        settings: load_settings_on(conn)?,
        providers: list_providers_on(conn)?,
        assistants: list_assistants_on(conn)?,
        active_thread_id: threads.first().map(|t| t.id.clone()),
        threads,
        ui_prefs_json,
        default_models_json: get_kv_meta_on(conn, "settings.default_models")?,
        active_nodes: Vec::new(),
        active_has_earlier_nodes: false,
        active_thread_spend_micros: None,
        active_pending_steering: Vec::new(),
        active_context_start_pin: None,
        active_checkpoints: Vec::new(),
        active_draft: None,
        event_cursor: i64::try_from(crate::harness_recovery::seed_latest_cursor(conn)?)
            .unwrap_or(i64::MAX),
    };
    if let Some(ref tid) = snap.active_thread_id {
        (snap.active_nodes, snap.active_has_earlier_nodes) =
            list_nodes_window_on(conn, tid, None, node_window_limit)?;
        if snap.active_has_earlier_nodes {
            snap.active_thread_spend_micros = Some(thread_spend_micros_on(conn, tid)?.as_micros());
        }
        snap.active_pending_steering = pending_steering_on(conn, tid, None)?;
        snap.active_context_start_pin =
            get_kv_meta_on(conn, &format!("thread_context_start:{tid}"))?;
        snap.active_checkpoints =
            list_checkpoints_metadata_on(conn, tid, DEFAULT_BOOT_CHECKPOINT_LIMIT)?;
        snap.active_draft = load_draft_on(conn, tid)?.map(|d| d.text);
    }
    Ok(snap)
}

pub(crate) fn health_on(conn: &Connection) -> BistreResult<StorageHealth> {
    let schema_version: u32 = conn
        .pragma_query_value(None, "user_version", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    let journal_mode: String = conn
        .pragma_query_value(None, "journal_mode", |row| row.get(0))
        .map_err(map_sqlite_err)?;
    let (thread_count, node_count): (i64, i64) = crate::query_one(
        conn,
        "SELECT (SELECT COUNT(*) FROM threads), (SELECT COUNT(*) FROM nodes)",
        [],
        |row| Ok((row.get(0)?, row.get(1)?)),
    )?;
    Ok(StorageHealth {
        schema_version,
        wal_mode_active: journal_mode.eq_ignore_ascii_case("wal"),
        thread_count: u64::try_from(thread_count).unwrap_or(0),
        node_count: u64::try_from(node_count).unwrap_or(0),
    })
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

pub(crate) fn load_settings_on(conn: &Connection) -> BistreResult<AppSettings> {
    match get_kv_meta_on(conn, KV_APP_SETTINGS_KEY)? {
        // Corrupt settings must not silently reset safety settings (such as the spending
        // limit) to defaults; the error surfaces and saving new settings replaces the row.
        Some(json) => serde_json::from_str::<AppSettings>(&json).map_err(|_| {
            BistreError::with_detail(DiagnosticKey::InvalidInput, "settings_json_corrupt")
        }),
        None => Ok(AppSettings::default()),
    }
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
        "DELETE FROM kv_meta WHERE key IN (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11)",
        rusqlite::params_from_iter(&keys),
    )
    .map(|_| ())
}

pub(crate) fn parse_bootstrap_marker(raw: &str) -> Option<(u32, FtsSecureDeleteStatus)> {
    let (v, b) = raw.split_once(':')?;
    match (v.parse::<u32>(), b.parse::<u8>()) {
        (Ok(ver), Ok(bits)) if bits <= 7 => Some((ver, FtsSecureDeleteStatus::from_bits(bits))),
        _ => None,
    }
}

pub(crate) fn record_bootstrap_version_on(
    conn: &Connection,
    status: FtsSecureDeleteStatus,
) -> BistreResult<()> {
    set_kv_meta_on(
        conn,
        KV_BOOTSTRAP_VERSION_KEY,
        &format!("{CURRENT_SCHEMA_VERSION}:{}", status.to_bits()),
    )
}

/// Fetches all startup `kv_meta` markers and the latest `engine_events_log.cursor` in one query.
pub(crate) fn load_startup_meta(conn: &Connection) -> BistreResult<StartupMeta> {
    const SQL: &str = "SELECT (SELECT value FROM kv_meta WHERE key = 'storage.clean_shutdown'), (SELECT value FROM kv_meta WHERE key = 'storage.last_full_integrity_check_ms'), (SELECT value FROM kv_meta WHERE key = 'storage.bootstrap_version'), (SELECT value FROM kv_meta WHERE key = 'search.fts_stale'), (SELECT value FROM kv_meta WHERE key = 'storage.forensic_scrub_pending'), (SELECT value FROM kv_meta WHERE key = 'prompts_builtin_seeded_v1'), COALESCE((SELECT MAX(cursor) FROM engine_events_log), 0)";
    conn.query_row(SQL, [], |r| {
        let s = |i| r.get::<_, Option<String>>(i);
        let (clean, last, boot, stale, scrub, legacy) = (s(0)?, s(1)?, s(2)?, s(3)?, s(4)?, s(5)?);
        let cached_fts_status = legacy
            .is_none()
            .then(|| boot.as_deref().and_then(parse_bootstrap_marker))
            .flatten()
            .filter(|(v, _)| *v == CURRENT_SCHEMA_VERSION)
            .map(|(_, st)| st);
        Ok(StartupMeta {
            clean_shutdown: clean.as_deref() == Some("1"),
            last_full_integrity_check_ms: last.and_then(|v| match v.parse::<i64>() {
                Ok(n) => Some(n),
                Err(_) => None,
            }),
            cached_fts_status,
            fts_stale: stale.as_deref() == Some("1"),
            forensic_scrub_pending: scrub.as_deref() == Some("1"),
            latest_cursor: u64::try_from(r.get::<_, i64>(6)?).unwrap_or(0),
        })
    })
    .map_err(map_sqlite_err)
}

/// Runs one-time seeding, legacy prompt cleanup, stale FTS5 rebuild, and FTS5 `secure-delete`
/// checks only when `migrated`, `search.fts_stale`, or an absent/outdated bootstrap marker requires it.
pub(crate) fn resolve_startup_bootstrap(
    conn: &mut Connection,
    migrated: bool,
    meta: &StartupMeta,
) -> BistreResult<(FtsRepairContext, bool)> {
    if !migrated
        && !meta.fts_stale
        && let Some(status) = meta.cached_fts_status
    {
        return Ok((FtsRepairContext::new(false, status), false));
    }
    ensure_default_workspace(conn)?;
    ensure_default_assistant_if_empty(conn)?;
    seed_builtin_providers_once(conn)?;
    crate::schema_v21::purge_legacy_builtin_prompts(conn)?;
    let fts_is_stale = meta.fts_stale && crate::search::rebuild_stale_search_index(conn);
    let fts_secure_delete = enable_fts5_secure_delete(conn)?;
    if !fts_is_stale {
        record_bootstrap_version_on(conn, fts_secure_delete)?;
    }
    Ok((FtsRepairContext::new(fts_is_stale, fts_secure_delete), true))
}

pub(crate) type ColdWriter = (
    crate::maintenance::clean_boot::WriterSlot,
    crate::maintenance::post_boot::StartupCheckOutcome,
    FtsRepairContext,
    u64,
    bool,
);

/// Verifies clean-boot stamp or falls back to synchronous cold SQLite open.
pub(crate) fn open_or_verify_writer(
    db_path: &Path,
    fast_sync: bool,
    has_backups: &std::sync::atomic::AtomicBool,
) -> BistreResult<ColdWriter> {
    use crate::durability::{exec_batch, harden_sqlite_sidecars, open_configured_writer};
    use crate::maintenance::{clean_boot, forensic_scrub, post_boot};
    let wal_clean = post_boot::is_wal_absent_or_empty(db_path);
    if let Some((startup, fts, cursor)) = clean_boot::try_verify_clean_boot(db_path, wal_clean)? {
        let slot = clean_boot::WriterSlot {
            conn: None,
            lazy_sync: Some(fast_sync),
        };
        return Ok((slot, startup, fts, cursor, false));
    }
    let mut conn = open_configured_writer(db_path, true)?;
    if fast_sync {
        exec_batch(
            &conn,
            "PRAGMA synchronous = OFF; PRAGMA temp_store = MEMORY;",
        )?;
    }
    let migrated = crate::schema::run_migrations(&mut conn, db_path, false)?;
    let meta = load_startup_meta(&conn)?;
    let startup =
        post_boot::evaluate_startup_integrity(&conn, db_path, migrated, wal_clean, &meta)?;
    let (fts, ran) = resolve_startup_bootstrap(&mut conn, migrated, &meta)?;
    if meta.forensic_scrub_pending {
        let sd = fts.secure_delete_status();
        forensic_scrub::run_pending_forensic_scrub_with_quiesce(
            &conn,
            db_path,
            sd,
            Some(&fts),
            None,
            Some(has_backups),
        )?;
    }
    if ran {
        harden_sqlite_sidecars(db_path);
    }
    let slot = clean_boot::WriterSlot {
        conn: Some(conn),
        lazy_sync: None,
    };
    Ok((slot, startup, fts, meta.latest_cursor, ran))
}
