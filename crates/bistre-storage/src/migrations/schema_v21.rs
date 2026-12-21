//! Idempotent `v20 -> v21` SQLite schema Expand migration for the local prompt library.
//!
//! Creates `prompt_templates`, migrates existing system prompt presets from `prompt_presets_json`
//! (both `kv_meta['app_settings_v1']` and legacy `kv_meta['settings.prompt_presets']`) into
//! `system`-scoped rows, and seeds curated built-in `user` starter templates once.

use std::collections::HashSet;
use std::path::Path;

use bistre_protocol::BistreResult;
use rusqlite::{Connection, OptionalExtension, Transaction, params};
use serde_json::Value;
use uuid::Uuid;

use crate::durability::map_sqlite_err;
use crate::{KV_APP_SETTINGS_KEY, now_unix_ms};

const KV_PROMPTS_SEEDED_KEY: &str = "prompts_builtin_seeded_v1";
const LEGACY_PROMPT_PRESETS_KV_KEY: &str = "settings.prompt_presets";
const MAX_MIGRATED_PRESETS: usize = 200;

const SCHEMA_V21_SQL: &str = "
CREATE TABLE IF NOT EXISTS prompt_templates (
    id TEXT PRIMARY KEY, title TEXT NOT NULL, body TEXT NOT NULL,
    tags_json TEXT NOT NULL DEFAULT '[]', scope TEXT NOT NULL CHECK(scope IN ('user', 'system')),
    is_builtin INTEGER NOT NULL DEFAULT 0, is_hidden INTEGER NOT NULL DEFAULT 0,
    usage_count INTEGER NOT NULL DEFAULT 0, created_at_ms INTEGER NOT NULL, updated_at_ms INTEGER NOT NULL
);
CREATE INDEX IF NOT EXISTS idx_prompt_templates_scope_updated ON prompt_templates(scope, is_hidden, updated_at_ms DESC);
CREATE INDEX IF NOT EXISTS idx_prompt_templates_usage ON prompt_templates(scope, usage_count DESC, updated_at_ms DESC);
";

const BUILTIN_STARTER_PROMPTS: [(&str, &str, &str, &str); 8] = [
    (
        "builtin_code_review",
        "Code review",
        "Review this {{language}} code with a focus on {{focus|correctness, edge cases, and maintainability}}. List concrete findings with brief fixes.",
        r#"["coding","review"]"#,
    ),
    (
        "builtin_explain_concept",
        "Explain simply",
        "Explain {{topic}} for {{audience|a practical newcomer}}. Use plain language, one concrete example, and end with 3 key takeaways.",
        r#"["learning","writing"]"#,
    ),
    (
        "builtin_summarize_notes",
        "Summarize notes",
        "Summarize the following notes as {{format|concise bullet points}}, highlighting decisions and open action items:\n\n{{notes}}",
        r#"["summary","writing"]"#,
    ),
    (
        "builtin_rewrite_polish",
        "Rewrite and polish",
        "Rewrite the text below in a {{tone|clear and concise}} tone while preserving the original meaning:\n\n{{text}}",
        r#"["writing","editing"]"#,
    ),
    (
        "builtin_debug_root_cause",
        "Debug root cause",
        "Help diagnose this issue.\nSymptom: {{symptom}}\nContext: {{context}}\nList the top hypotheses ranked by likelihood and the fastest check to isolate each.",
        r#"["coding","debugging"]"#,
    ),
    (
        "builtin_spec_outline",
        "Technical outline",
        "Draft a concise technical outline for {{topic}} aimed at {{audience|engineers}}. Include goals, constraints, trade-offs, and verification steps.",
        r#"["planning","writing"]"#,
    ),
    (
        "builtin_step_by_step",
        "Step-by-step plan",
        "Break the goal into clear, ordered steps with prerequisites, risks, and how to verify each step.",
        r#"["planning"]"#,
    ),
    (
        "builtin_concise_tldr",
        "Concise summary",
        "Summarize the key points in at most 5 short bullets, leading with the main conclusion.",
        r#"["summary"]"#,
    ),
];

/// Runs the idempotent `v20 -> v21` migration step when `PRAGMA user_version < 21`.
pub(crate) fn apply_if_needed(conn: &mut Connection, db_path: &Path) -> BistreResult<()> {
    crate::schema::run_tx_migration(conn, db_path, 21, "v20_to_v21", apply_v20_to_v21_tx)
}

/// Applies the `v20 -> v21` Expand migration inside the caller's `BEGIN IMMEDIATE` transaction.
pub(crate) fn apply_v20_to_v21_tx(tx: &Transaction<'_>) -> BistreResult<()> {
    tx.execute_batch(SCHEMA_V21_SQL).map_err(|err| {
        tracing::error!(error = %err, "sqlite migration v20_to_v21 DDL failed");
        map_sqlite_err(err)
    })?;
    let now = now_unix_ms();
    migrate_legacy_prompt_presets_tx(tx, now)?;
    seed_builtin_prompts_once_tx(tx, now)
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
        .query_map([], |r| Ok((r.get::<_, String>(0)?, r.get::<_, String>(1)?)))
        .map_err(map_sqlite_err)?
        .collect::<Result<_, _>>()
        .map_err(map_sqlite_err)?;
    let mut candidates = Vec::new();
    if let Some(settings) = read_kv_opt_tx(tx, KV_APP_SETTINGS_KEY)?
        && let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&settings)
        && let Some(Value::String(raw)) = map.get("prompt_presets_json")
    {
        collect_preset_pairs(raw, &mut candidates);
    }
    if let Some(legacy_kv) = read_kv_opt_tx(tx, LEGACY_PROMPT_PRESETS_KV_KEY)? {
        collect_preset_pairs(&legacy_kv, &mut candidates);
    }
    for (idx, (title, body)) in candidates
        .into_iter()
        .take(MAX_MIGRATED_PRESETS)
        .enumerate()
    {
        if !existing.insert((title.clone(), body.clone())) {
            continue;
        }
        let ts = now.saturating_sub(i64::try_from(idx).unwrap_or(0));
        tx.execute(
            "INSERT INTO prompt_templates (id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, '[]', 'system', 0, 0, 0, ?4, ?4)",
            params![Uuid::now_v7().to_string(), title, body, ts],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn collect_preset_pairs(raw: &str, out: &mut Vec<(String, String)>) {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return;
    }
    let Ok(Value::Array(items)) = serde_json::from_str::<Value>(trimmed) else {
        tracing::warn!("skipping malformed legacy prompt_presets_json during v21 migration");
        return;
    };
    for item in items.into_iter().take(MAX_MIGRATED_PRESETS) {
        if let Some(obj) = item.as_object()
            && let Some(name) = obj.get("name").and_then(Value::as_str).map(str::trim)
            && let Some(text) = obj.get("text").and_then(Value::as_str).map(str::trim)
            && !name.is_empty()
            && !text.is_empty()
        {
            out.push((name.to_owned(), text.to_owned()));
        }
    }
}

fn seed_builtin_prompts_once_tx(tx: &Transaction<'_>, now: i64) -> BistreResult<()> {
    if read_kv_opt_tx(tx, KV_PROMPTS_SEEDED_KEY)?.is_some() {
        return Ok(());
    }
    for (idx, (id, title, body, tags_json)) in BUILTIN_STARTER_PROMPTS.iter().enumerate() {
        let ts = now.saturating_sub(i64::try_from(idx).unwrap_or(0));
        tx.execute(
            "INSERT OR IGNORE INTO prompt_templates (id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms) VALUES (?1, ?2, ?3, ?4, 'user', 1, 0, 0, ?5, ?5)",
            params![id, title, body, tags_json, ts],
        )
        .map_err(map_sqlite_err)?;
    }
    tx.execute(
        "INSERT OR REPLACE INTO kv_meta (key, value) VALUES (?1, '1')",
        params![KV_PROMPTS_SEEDED_KEY],
    )
    .map_err(map_sqlite_err)?;
    Ok(())
}
