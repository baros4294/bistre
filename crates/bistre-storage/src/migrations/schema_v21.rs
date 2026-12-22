//! Idempotent `v20 -> v21` SQLite schema Expand migration for the local prompt library.
//!
//! Creates `prompt_templates` and migrates existing system prompt presets from `prompt_presets_json`
//! (both `kv_meta['app_settings_v1']` and legacy `kv_meta['settings.prompt_presets']`) into
//! `system`-scoped rows. Zero hardcoded starter prompts are seeded.

use std::collections::HashSet;

use bistre_protocol::BistreResult;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::Value;
use uuid::Uuid;

use crate::durability::{self, map_sqlite_err};
use crate::thread_repo::exec_cached;
use crate::{KV_APP_SETTINGS_KEY, now_unix_ms};

const LEGACY_PROMPTS_SEEDED_KV_KEY: &str = "prompts_builtin_seeded_v1";
const LEGACY_PROMPT_PRESETS_KV_KEY: &str = "settings.prompt_presets";
const MAX_MIGRATED_PRESETS: usize = 200;

const SCHEMA_V21_SQL: &str = "CREATE TABLE IF NOT EXISTS prompt_templates ( id TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL, tags_json TEXT NOT NULL DEFAULT '[]', scope TEXT NOT NULL CHECK(scope IN ('user', 'system')), is_builtin INTEGER NOT NULL DEFAULT 0, is_hidden INTEGER NOT NULL DEFAULT 0, usage_count INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL ); CREATE INDEX IF NOT EXISTS idx_prompt_templates_scope_updated ON prompt_templates(scope, is_hidden, updated_at_ms DESC); CREATE INDEX IF NOT EXISTS idx_prompt_templates_usage ON prompt_templates(scope, usage_count DESC, updated_at_ms DESC);";

/// Applies the `v20 -> v21` Expand migration inside the caller's `BEGIN IMMEDIATE` transaction.
pub(crate) fn apply_v20_to_v21_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(SCHEMA_V21_SQL).map_err(map_sqlite_err)?;
    let now = now_unix_ms();
    migrate_legacy_prompt_presets_tx(tx, now)
}

/// Removes any legacy hardcoded `is_builtin = 1` starter prompts and seed marker from existing
/// databases while leaving all user-created and migrated system prompts intact.
pub(crate) fn purge_legacy_builtin_prompts(conn: &Connection) -> BistreResult<()> {
    if durability::query_exists(
        conn,
        "SELECT EXISTS(SELECT 1 FROM prompt_templates WHERE is_builtin = 1) \
         OR EXISTS(SELECT 1 FROM kv_meta WHERE key = ?1)",
        LEGACY_PROMPTS_SEEDED_KV_KEY,
    )? {
        exec_cached(
            conn,
            "DELETE FROM prompt_templates WHERE is_builtin = 1",
            [],
        )?;
        exec_cached(
            conn,
            "DELETE FROM kv_meta WHERE key = ?1",
            [LEGACY_PROMPTS_SEEDED_KV_KEY],
        )?;
    }
    Ok(())
}

fn read_kv_opt_tx(tx: &Transaction<'_>, key: &str) -> BistreResult<Option<String>> {
    tx.query_row(
        "SELECT value FROM kv_meta WHERE key = ?1",
        params![key],
        |r| r.get(0),
    )
    .optional()
    .map_err(map_sqlite_err)
}

fn migrate_legacy_prompt_presets_tx(tx: &Transaction<'_>, now: i64) -> BistreResult<()> {
    let mut stmt = tx
        .prepare("SELECT title, body FROM prompt_templates WHERE scope = 'system'")
        .map_err(map_sqlite_err)?;
    let mut existing: HashSet<(String, String)> = stmt
        .query_map([], |r| Ok((r.get(0)?, r.get(1)?)))
        .map_err(map_sqlite_err)?
        .collect::<Result<_, _>>()
        .map_err(map_sqlite_err)?;
    let from_settings = read_kv_opt_tx(tx, KV_APP_SETTINGS_KEY)?.and_then(|s| {
        let Ok(v) = serde_json::from_str::<Value>(&s) else {
            return None;
        };
        v.get("prompt_presets_json")?.as_str().map(str::to_owned)
    });
    let from_legacy = read_kv_opt_tx(tx, LEGACY_PROMPT_PRESETS_KV_KEY)?;
    let mut candidates = Vec::new();
    for raw in [from_settings, from_legacy].into_iter().flatten() {
        let Ok(Value::Array(items)) = serde_json::from_str::<Value>(raw.trim()) else {
            continue;
        };
        for item in items.iter().take(MAX_MIGRATED_PRESETS) {
            let f = |k| {
                item.get(k)
                    .and_then(Value::as_str)
                    .map(str::trim)
                    .filter(|s| !s.is_empty())
            };
            if let (Some(n), Some(t)) = (f("name"), f("text")) {
                candidates.push((n.to_owned(), t.to_owned()));
            }
        }
    }
    for (idx, (title, body)) in candidates
        .into_iter()
        .take(MAX_MIGRATED_PRESETS)
        .enumerate()
    {
        if existing.insert((title.clone(), body.clone())) {
            let ts = now.saturating_sub(i64::try_from(idx).unwrap_or(0));
            tx.execute(
                "INSERT INTO prompt_templates (id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, '[]', 'system', 0, 0, 0, ?4, ?4)",
                params![Uuid::now_v7().to_string(), title, body, ts],
            )
            .map_err(map_sqlite_err)?;
        }
    }
    Ok(())
}
