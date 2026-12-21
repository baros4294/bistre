//! Single-snapshot cold-start state loader (`load_boot_snapshot`) and shared connection-level
//! read helpers reused across `StorageHandle` methods.

use bistre_protocol::{
    AppHealthSnapshot, AppSettings, BistreError, BistreResult, BootSnapshot, DiagnosticKey,
    DraftRecord,
};
use rusqlite::Connection;

use crate::catalog_repo::{list_assistants_on, list_providers_on};
use crate::durability::map_sqlite_err;
use crate::harness::list_pending_steering_on;
use crate::thread_queries::{list_checkpoints_metadata_on, list_nodes_window_on, list_threads_on};
use crate::wallet_repo::thread_spend_micros_on;
use crate::{KV_APP_SETTINGS_KEY, StorageHandle, StorageHealth};

const DEFAULT_BOOT_CHECKPOINT_LIMIT: u32 = 50;

impl StorageHandle {
    /// Loads the entire desktop boot state in ONE pooled reader + ONE `BEGIN DEFERRED` snapshot.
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
    let event_cursor: i64 = conn
        .prepare_cached("SELECT COALESCE(MAX(cursor), 0) FROM engine_events_log")
        .map_err(map_sqlite_err)?
        .query_row([], |row| row.get(0))
        .map_err(map_sqlite_err)?;

    let mut snap = BootSnapshot {
        health: AppHealthSnapshot {
            core_version: String::new(),
            schema_version: sh.schema_version,
            wal_mode_active: sh.wal_mode_active,
            thread_count: sh.thread_count,
            node_count: sh.node_count,
            active_runs: 0,
            status_key: DiagnosticKey::Ok,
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
        event_cursor,
    };
    if let Some(ref tid) = snap.active_thread_id {
        let (nodes, has_earlier) = list_nodes_window_on(conn, tid, None, node_window_limit)?;
        snap.active_nodes = nodes;
        snap.active_has_earlier_nodes = has_earlier;
        if has_earlier {
            snap.active_thread_spend_micros = Some(thread_spend_micros_on(conn, tid)?.as_micros());
        }
        snap.active_pending_steering = list_pending_steering_on(conn, tid)?;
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
    let (thread_count, node_count): (i64, i64) = conn
        .prepare_cached("SELECT (SELECT COUNT(*) FROM threads), (SELECT COUNT(*) FROM nodes)")
        .map_err(map_sqlite_err)?
        .query_row([], |row| Ok((row.get(0)?, row.get(1)?)))
        .map_err(map_sqlite_err)?;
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
    conn.prepare_cached("INSERT OR REPLACE INTO kv_meta (key, value) VALUES (?1, ?2)")
        .map_err(map_sqlite_err)?
        .execute([key, value])
        .map_err(map_sqlite_err)?;
    Ok(())
}

pub(crate) fn delete_kv_meta_on(conn: &Connection, key: &str) -> BistreResult<()> {
    conn.prepare_cached("DELETE FROM kv_meta WHERE key = ?1")
        .map_err(map_sqlite_err)?
        .execute([key])
        .map_err(map_sqlite_err)?;
    Ok(())
}

pub(crate) fn delete_thread_kv_meta_batched(
    tx: &rusqlite::Transaction<'_>,
    thread_id: &str,
) -> BistreResult<()> {
    let keys: [String; 10] =
        crate::thread_repo::THREAD_KV_PREFIXES.map(|prefix| format!("{prefix}{thread_id}"));
    tx.prepare_cached("DELETE FROM kv_meta WHERE key IN (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10)")
        .map_err(map_sqlite_err)?
        .execute(rusqlite::params![
            &keys[0], &keys[1], &keys[2], &keys[3], &keys[4], &keys[5], &keys[6], &keys[7],
            &keys[8], &keys[9],
        ])
        .map_err(map_sqlite_err)?;
    Ok(())
}
