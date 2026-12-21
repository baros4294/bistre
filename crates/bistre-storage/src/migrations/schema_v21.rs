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

const SCHEMA_V21_SQL: &str = r"
CREATE TABLE IF NOT EXISTS prompt_templates (
    id TEXT PRIMARY KEY,
    title TEXT NOT NULL,
    body TEXT NOT NULL,
    tags_json TEXT NOT NULL DEFAULT '[]',
    scope TEXT NOT NULL CHECK(scope IN ('user', 'system')),
    is_builtin INTEGER NOT NULL DEFAULT 0,
    is_hidden INTEGER NOT NULL DEFAULT 0,
    usage_count INTEGER NOT NULL DEFAULT 0,
    created_at_ms INTEGER NOT NULL,
    updated_at_ms INTEGER NOT NULL
);

CREATE INDEX IF NOT EXISTS idx_prompt_templates_scope_updated
    ON prompt_templates(scope, is_hidden, updated_at_ms DESC);

CREATE INDEX IF NOT EXISTS idx_prompt_templates_usage
    ON prompt_templates(scope, usage_count DESC, updated_at_ms DESC);
";

struct BuiltinStarterPrompt {
    id: &'static str,
    title: &'static str,
    body: &'static str,
    tags_json: &'static str,
}

const BUILTIN_STARTER_PROMPTS: [BuiltinStarterPrompt; 8] = [
    BuiltinStarterPrompt {
        id: "builtin_code_review",
        title: "Code review",
        body: "Review this {{language}} code with a focus on {{focus|correctness, edge cases, and maintainability}}. List concrete findings with brief fixes.",
        tags_json: r#"["coding","review"]"#,
    },
    BuiltinStarterPrompt {
        id: "builtin_explain_concept",
        title: "Explain simply",
        body: "Explain {{topic}} for {{audience|a practical newcomer}}. Use plain language, one concrete example, and end with 3 key takeaways.",
        tags_json: r#"["learning","writing"]"#,
    },
    BuiltinStarterPrompt {
        id: "builtin_summarize_notes",
        title: "Summarize notes",
        body: "Summarize the following notes as {{format|concise bullet points}}, highlighting decisions and open action items:\n\n{{notes}}",
        tags_json: r#"["summary","writing"]"#,
    },
    BuiltinStarterPrompt {
        id: "builtin_rewrite_polish",
        title: "Rewrite and polish",
        body: "Rewrite the text below in a {{tone|clear and concise}} tone while preserving the original meaning:\n\n{{text}}",
        tags_json: r#"["writing","editing"]"#,
    },
    BuiltinStarterPrompt {
        id: "builtin_debug_root_cause",
        title: "Debug root cause",
        body: "Help diagnose this issue.\nSymptom: {{symptom}}\nContext: {{context}}\nList the top hypotheses ranked by likelihood and the fastest check to isolate each.",
        tags_json: r#"["coding","debugging"]"#,
    },
    BuiltinStarterPrompt {
        id: "builtin_spec_outline",
        title: "Technical outline",
        body: "Draft a concise technical outline for {{topic}} aimed at {{audience|engineers}}. Include goals, constraints, trade-offs, and verification steps.",
        tags_json: r#"["planning","writing"]"#,
    },
    BuiltinStarterPrompt {
        id: "builtin_step_by_step",
        title: "Step-by-step plan",
        body: "Break the goal into clear, ordered steps with prerequisites, risks, and how to verify each step.",
        tags_json: r#"["planning"]"#,
    },
    BuiltinStarterPrompt {
        id: "builtin_concise_tldr",
        title: "Concise summary",
        body: "Summarize the key points in at most 5 short bullets, leading with the main conclusion.",
        tags_json: r#"["summary"]"#,
    },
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
    seed_builtin_prompts_once_tx(tx, now)?;
    Ok(())
}

fn migrate_legacy_prompt_presets_tx(tx: &Transaction<'_>, now: i64) -> BistreResult<()> {
    let mut existing_pairs = load_existing_system_pairs_tx(tx)?;
    let mut candidates: Vec<(String, String)> = Vec::new();

    if let Some(settings_json) = read_kv_opt_tx(tx, KV_APP_SETTINGS_KEY)?
        && let Ok(Value::Object(map)) = serde_json::from_str::<Value>(&settings_json)
        && let Some(Value::String(raw_presets)) = map.get("prompt_presets_json")
    {
        collect_preset_pairs(raw_presets, &mut candidates);
    }

    if let Some(legacy_kv) = read_kv_opt_tx(tx, LEGACY_PROMPT_PRESETS_KV_KEY)? {
        collect_preset_pairs(&legacy_kv, &mut candidates);
    }

    for (idx, (title, body)) in candidates
        .into_iter()
        .take(MAX_MIGRATED_PRESETS)
        .enumerate()
    {
        let key = (title.clone(), body.clone());
        if !existing_pairs.insert(key) {
            continue;
        }
        let id = Uuid::now_v7().to_string();
        let ts = now.saturating_sub(i64::try_from(idx).unwrap_or(0));
        tx.execute(
            "INSERT INTO prompt_templates
                (id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms)
             VALUES (?1, ?2, ?3, '[]', 'system', 0, 0, 0, ?4, ?4)",
            params![id, title, body, ts],
        )
        .map_err(map_sqlite_err)?;
    }
    Ok(())
}

fn load_existing_system_pairs_tx(tx: &Transaction<'_>) -> BistreResult<HashSet<(String, String)>> {
    let mut stmt = tx
        .prepare("SELECT title, body FROM prompt_templates WHERE scope = 'system'")
        .map_err(map_sqlite_err)?;
    let rows = stmt
        .query_map([], |row| {
            Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?))
        })
        .map_err(map_sqlite_err)?;
    let mut pairs = HashSet::new();
    for row in rows {
        pairs.insert(row.map_err(map_sqlite_err)?);
    }
    Ok(pairs)
}

fn read_kv_opt_tx(tx: &Transaction<'_>, key: &str) -> BistreResult<Option<String>> {
    tx.query_row(
        "SELECT value FROM kv_meta WHERE key = ?1",
        params![key],
        |row| row.get(0),
    )
    .optional()
    .map_err(map_sqlite_err)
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
        let Some(obj) = item.as_object() else {
            continue;
        };
        let Some(name) = obj.get("name").and_then(Value::as_str).map(str::trim) else {
            continue;
        };
        let Some(text) = obj.get("text").and_then(Value::as_str).map(str::trim) else {
            continue;
        };
        if name.is_empty() || text.is_empty() {
            continue;
        }
        out.push((name.to_owned(), text.to_owned()));
    }
}

fn seed_builtin_prompts_once_tx(tx: &Transaction<'_>, now: i64) -> BistreResult<()> {
    let already_seeded = read_kv_opt_tx(tx, KV_PROMPTS_SEEDED_KEY)?.is_some();
    if already_seeded {
        return Ok(());
    }
    for (idx, item) in BUILTIN_STARTER_PROMPTS.iter().enumerate() {
        let ts = now.saturating_sub(i64::try_from(idx).unwrap_or(0));
        tx.execute(
            "INSERT OR IGNORE INTO prompt_templates
                (id, title, body, tags_json, scope, is_builtin, is_hidden, usage_count, created_at_ms, updated_at_ms)
             VALUES (?1, ?2, ?3, ?4, 'user', 1, 0, 0, ?5, ?5)",
            params![item.id, item.title, item.body, item.tags_json, ts],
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
