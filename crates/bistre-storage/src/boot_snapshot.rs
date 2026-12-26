//! Single-snapshot cold-start state loader (`load_boot_snapshot`) and shared connection-level
//! read/open helpers reused across `StorageHandle` methods.

use std::path::Path;

use bistre_protocol::{
    AppHealthSnapshot, AppSettings, BistreError, BistreResult, BootSnapshot, DiagnosticKey,
    DraftRecord,
};
use rusqlite::Connection;

use crate::catalog_repo::{list_assistants_on, list_providers_on};
use crate::durability::{
    enable_fts5_secure_delete, exec_batch, harden_sqlite_sidecars, map_sqlite_err,
    open_configured_writer,
};
use crate::schema::{ensure_default_assistant_if_empty, seed_builtin_providers_once};
use crate::steering_repo::pending_steering_on;
use crate::thread_queries::{list_checkpoints_metadata_on, list_nodes_window_on, list_threads_on};
use crate::wallet_repo::thread_spend_micros_on;
use crate::{KV_APP_SETTINGS_KEY, StorageHandle, StorageHealth};

const DEFAULT_BOOT_CHECKPOINT_LIMIT: u32 = 50;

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
        "DELETE FROM kv_meta WHERE key IN (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)",
        rusqlite::params_from_iter(&keys),
    )
    .map(|_| ())
}

pub(crate) struct OpenedWriter {
    pub(crate) conn: Connection,
    pub(crate) fts_stale: bool,
    pub(crate) latest_cursor: u64,
    pub(crate) boot_integrity_skipped: bool,
}

struct BootKvFlags {
    providers_seeded: bool,
    openrouter_seeded: bool,
    fts_stale: bool,
    clean_shutdown_raw: Option<String>,
}

fn load_boot_kv_flags(conn: &Connection) -> BistreResult<BootKvFlags> {
    let rows = crate::query_all(
        conn,
        "SELECT key, value FROM kv_meta WHERE key IN (?1, ?2, ?3, ?4)",
        rusqlite::params![
            crate::KV_PROVIDERS_SEEDED_KEY,
            crate::KV_OPENROUTER_SEEDED_KEY,
            "search.fts_stale",
            crate::KV_CLEAN_SHUTDOWN_KEY
        ],
        |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
    )?;
    let mut flags = BootKvFlags {
        providers_seeded: false,
        openrouter_seeded: false,
        fts_stale: false,
        clean_shutdown_raw: None,
    };
    for (k, v) in rows {
        match k.as_str() {
            k if k == crate::KV_PROVIDERS_SEEDED_KEY => flags.providers_seeded = true,
            k if k == crate::KV_OPENROUTER_SEEDED_KEY => flags.openrouter_seeded = true,
            "search.fts_stale" => flags.fts_stale = v == "1",
            k if k == crate::KV_CLEAN_SHUTDOWN_KEY => flags.clean_shutdown_raw = Some(v),
            _ => {}
        }
    }
    Ok(flags)
}

fn clear_clean_shutdown_marker_fast(conn: &mut Connection, fast_sync: bool) -> BistreResult<()> {
    // Clearing the transient boot marker with `synchronous = NORMAL` writes the WAL frame into the
    // OS page cache immediately (so forced drops / SIGKILL always see it absent) without blocking
    // cold start on an `fdatasync`. If power fails before any user write, zero user data changed
    // since the prior clean shutdown; the first real write runs under `synchronous = FULL` and
    // fsyncs the WAL atomically.
    if !fast_sync {
        exec_batch(conn, "PRAGMA synchronous = NORMAL;")?;
    }
    let res = crate::run_tx(conn, |tx| {
        delete_kv_meta_on(tx, crate::KV_CLEAN_SHUTDOWN_KEY)
    });
    if !fast_sync {
        let restore = exec_batch(conn, "PRAGMA synchronous = FULL;");
        res?;
        restore?;
        return Ok(());
    }
    res
}

/// Opens the canonical writer connection, initializes Schema v1 if new, seeds defaults,
/// clears any prior `storage.clean_shutdown` marker atomically, gates synchronous integrity
/// verification on that marker, and enables FTS5 `secure-delete = 1`.
pub(crate) fn open_and_init_writer(db_path: &Path, fast_sync: bool) -> BistreResult<OpenedWriter> {
    let mut conn = open_configured_writer(db_path, true)?;
    if fast_sync {
        exec_batch(
            &conn,
            "PRAGMA synchronous = OFF; PRAGMA temp_store = MEMORY;",
        )?;
    }
    let initialized = crate::schema::run_migrations(&mut conn, db_path, false)?;
    ensure_default_assistant_if_empty(&conn)?;
    let (fts_stale, clean_shutdown) = if initialized {
        seed_builtin_providers_once(&conn)?;
        (false, false)
    } else {
        let flags = load_boot_kv_flags(&conn)?;
        if !flags.providers_seeded || !flags.openrouter_seeded {
            seed_builtin_providers_once(&conn)?;
        }
        let stale = if flags.fts_stale {
            crate::search::rebuild_stale_search_index(&mut conn)
        } else {
            false
        };
        let is_clean =
            flags.clean_shutdown_raw.as_deref() == Some(crate::CLEAN_SHUTDOWN_MARKER_VALUE);
        if flags.clean_shutdown_raw.is_some() {
            clear_clean_shutdown_marker_fast(&mut conn, fast_sync)?;
        }
        (stale, is_clean)
    };
    let boot_integrity_skipped = !initialized && !fast_sync && clean_shutdown;
    if !initialized && !fast_sync && !clean_shutdown {
        crate::durability::verify_db_integrity(&conn, db_path)?;
    }
    let _fts_secure_delete = enable_fts5_secure_delete(&conn)?;
    if initialized {
        harden_sqlite_sidecars(db_path);
    }
    let latest_cursor = crate::harness_recovery::seed_latest_cursor(&conn)?;
    Ok(OpenedWriter {
        conn,
        fts_stale,
        latest_cursor,
        boot_integrity_skipped,
    })
}
