//! Single-statement batched SQLite query for cold-start `BootSnapshot` loading.
//!
//! Replaces 9 sequential read queries inside `load_boot_snapshot_in_tx` and
//! `hydrate_boot_active_thread` with one CTE + `UNION ALL` round-trip over the
//! shared `BEGIN DEFERRED` snapshot.

use bistre_protocol::{
    AssistantRecord, BistreError, BistreResult, DiagnosticKey, KV_UI_PREFS_KEY, NodeRecord,
    NodeRole, ProviderDialect, ProviderProfile, ThreadMode, ThreadSummary,
};
use rusqlite::{Connection, Row, params};

use crate::boot_snapshot::{BOOT_THREADS_PAGE_SIZE, KV_DEFAULT_MODELS_KEY};
use crate::durability::map_sqlite_err;
use crate::thread_snapshot::{ThreadKvExtras, decode_pinned_ids};
use crate::{KV_APP_SETTINGS_KEY, StorageHealth, opt_i64_to_u32};

const MAX_BOOT_NODE_WINDOW_LIMIT: usize = 10_000;
const ROW_TAG_META: i64 = 0;
const ROW_TAG_THREAD: i64 = 1;
const ROW_TAG_PROVIDER: i64 = 2;
const ROW_TAG_ASSISTANT: i64 = 3;
const ROW_TAG_KV: i64 = 4;
const ROW_TAG_NODE: i64 = 5;

const BATCHED_BOOT_SNAPSHOT_SQL: &str = "\
WITH top_threads AS ( \
  SELECT id, workspace_id, title, mode, topic, assistant_id, is_pinned, \
         active_head_node_id, provider_id_override, model_id_override, \
         system_prompt_override, temperature_milli, max_output_tokens, \
         top_p_milli, created_at_ms, updated_at_ms \
  FROM threads \
  ORDER BY is_pinned DESC, updated_at_ms DESC \
  LIMIT ?1 \
), \
active_tid AS ( \
  SELECT id FROM top_threads LIMIT 1 \
) \
SELECT 0, \
       (SELECT user_version FROM pragma_user_version), \
       (SELECT journal_mode FROM pragma_journal_mode), \
       COALESCE((SELECT MAX(cursor) FROM engine_events_log), 0), \
       (SELECT text FROM drafts WHERE thread_id = (SELECT id FROM active_tid)), \
       CASE WHEN EXISTS(SELECT 1 FROM nodes WHERE thread_id = (SELECT id FROM active_tid) AND kind = 'branch_fold') THEN 1 ELSE 0 END, \
       NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
UNION ALL \
SELECT 1, \
       id, workspace_id, title, mode, topic, assistant_id, is_pinned, \
       active_head_node_id, provider_id_override, model_id_override, \
       system_prompt_override, temperature_milli, max_output_tokens, \
       top_p_milli, created_at_ms, updated_at_ms \
FROM top_threads \
UNION ALL \
SELECT 2, \
       id, name, dialect, base_url, default_model, key_hint, is_enabled, \
       is_builtin, use_server_state_cache, icon_slug, custom_icon_path, \
       created_at_ms, updated_at_ms, NULL, NULL, NULL \
FROM providers \
UNION ALL \
SELECT 3, \
       id, name, role_subtitle, system_prompt, default_mode, badge_code, \
       icon_slug, default_provider_id, default_model_id, temperature_milli, \
       max_output_tokens, top_p_milli, is_builtin, created_at_ms, NULL, NULL \
FROM assistants \
UNION ALL \
SELECT 4, \
       key, value, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
FROM kv_meta \
WHERE key IN (?2, ?3, ?4) \
UNION ALL \
SELECT 4, \
       kv_meta.key, kv_meta.value, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
FROM active_tid \
JOIN kv_meta ON kv_meta.key IN ( \
  'thread_context_start:' || active_tid.id, \
  'thread_pinned_nodes:' || active_tid.id, \
  'thread_spend_limit:' || active_tid.id, \
  'thread_reply_prefill:' || active_tid.id, \
  'thread_excluded:' || active_tid.id, \
  'thread_goal:' || active_tid.id, \
  'thread_persistent:' || active_tid.id \
) \
UNION ALL \
SELECT 5, \
       id, parent_id, role, content, provider_meta_json, created_at_ms, rowid, \
       NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
FROM ( \
  SELECT id, parent_id, role, content, provider_meta_json, created_at_ms, rowid \
  FROM nodes \
  WHERE thread_id = (SELECT id FROM active_tid) \
  ORDER BY rowid DESC \
  LIMIT ?5 \
)";

pub(crate) struct BatchedBootRaw {
    pub(crate) health: StorageHealth,
    pub(crate) latest_cursor: u64,
    pub(crate) threads: Vec<ThreadSummary>,
    pub(crate) has_more_threads: bool,
    pub(crate) providers: Vec<ProviderProfile>,
    pub(crate) assistants: Vec<AssistantRecord>,
    pub(crate) ui_prefs_raw: Option<String>,
    pub(crate) default_models_raw: Option<String>,
    pub(crate) settings_raw: Option<String>,
    pub(crate) active_nodes: Vec<NodeRecord>,
    pub(crate) active_has_earlier: bool,
    pub(crate) active_history_rev: i64,
    pub(crate) active_draft: Option<String>,
    pub(crate) active_has_branch_folds: bool,
    pub(crate) active_kv: ThreadKvExtras,
}

fn col_str<'a>(row: &'a Row<'_>, idx: usize) -> rusqlite::Result<&'a str> {
    row.get_ref(idx)?.as_str().map_err(|err| {
        rusqlite::Error::FromSqlConversionFailure(idx, rusqlite::types::Type::Text, Box::new(err))
    })
}

fn map_batched_thread(row: &Row<'_>) -> rusqlite::Result<ThreadSummary> {
    Ok(ThreadSummary {
        id: row.get(1)?,
        workspace_id: row.get(2)?,
        title: row.get(3)?,
        mode: crate::query_util::parse_sql_enum(
            4,
            col_str(row, 4)?,
            ThreadMode::try_parse,
            "thread_mode",
        )?,
        topic: row.get(5)?,
        assistant_id: row.get(6)?,
        is_pinned: row.get::<_, i64>(7)? != 0,
        active_head_node_id: row.get(8)?,
        provider_id_override: row.get(9)?,
        model_id_override: row.get(10)?,
        system_prompt_override: row.get(11)?,
        temperature_milli: opt_i64_to_u32(row.get(12)?),
        max_output_tokens: opt_i64_to_u32(row.get(13)?),
        top_p_milli: opt_i64_to_u32(row.get(14)?),
        created_at_ms: row.get(15)?,
        updated_at_ms: row.get(16)?,
    })
}

fn map_batched_provider(row: &Row<'_>) -> rusqlite::Result<ProviderProfile> {
    let dialect = ProviderDialect::parse(col_str(row, 3)?);
    let key_hint: String = row.get(6)?;
    let icon_slug_raw = col_str(row, 10)?;
    let icon_slug = if icon_slug_raw.trim().is_empty() {
        dialect.default_icon_slug().to_owned()
    } else {
        icon_slug_raw.to_owned()
    };
    Ok(ProviderProfile {
        id: row.get(1)?,
        name: row.get(2)?,
        dialect,
        base_url: row.get(4)?,
        default_model: row.get(5)?,
        has_api_key: !key_hint.is_empty(),
        key_hint,
        is_enabled: row.get::<_, i64>(7)? != 0,
        is_builtin: row.get::<_, i64>(8)? != 0,
        use_server_state_cache: row.get::<_, i64>(9)? != 0,
        icon_slug,
        custom_icon_path: row.get(11)?,
        created_at_ms: row.get(12)?,
        updated_at_ms: row.get(13)?,
    })
}

fn map_batched_assistant(row: &Row<'_>) -> rusqlite::Result<AssistantRecord> {
    Ok(AssistantRecord {
        id: row.get(1)?,
        name: row.get(2)?,
        role_subtitle: row.get(3)?,
        system_prompt: row.get(4)?,
        default_mode: crate::query_util::parse_sql_enum(
            5,
            col_str(row, 5)?,
            ThreadMode::try_parse,
            "thread_mode",
        )?,
        badge_code: row.get(6)?,
        icon_slug: row.get(7)?,
        default_provider_id: row.get(8)?,
        default_model_id: row.get(9)?,
        temperature_milli: opt_i64_to_u32(row.get(10)?),
        max_output_tokens: opt_i64_to_u32(row.get(11)?),
        top_p_milli: opt_i64_to_u32(row.get(12)?),
        is_builtin: row.get::<_, i64>(13)? != 0,
        created_at_ms: row.get(14)?,
    })
}

fn map_batched_node(row: &Row<'_>, active_tid: &str) -> rusqlite::Result<NodeRecord> {
    Ok(NodeRecord {
        id: row.get(1)?,
        thread_id: active_tid.to_owned(),
        parent_id: row.get(2)?,
        role: crate::query_util::parse_sql_enum(
            3,
            col_str(row, 3)?,
            NodeRole::try_parse,
            "node_role",
        )?,
        content: row.get(4)?,
        provider_meta_json: row.get(5)?,
        created_at_ms: row.get(6)?,
    })
}

fn parse_persistent_override(raw: &str) -> Option<bool> {
    match raw.trim() {
        "1" | "true" => Some(true),
        "0" | "false" => Some(false),
        _ => None,
    }
}

fn apply_kv_entry(
    key: &str,
    value: String,
    active_tid: Option<&str>,
    ui_prefs_raw: &mut Option<String>,
    default_models_raw: &mut Option<String>,
    settings_raw: &mut Option<String>,
    active_kv: &mut ThreadKvExtras,
) {
    match key {
        KV_UI_PREFS_KEY => {
            *ui_prefs_raw = Some(value);
            return;
        }
        KV_DEFAULT_MODELS_KEY => {
            *default_models_raw = Some(value);
            return;
        }
        KV_APP_SETTINGS_KEY => {
            *settings_raw = Some(value);
            return;
        }
        _ => {}
    }
    let Some(tid) = active_tid else {
        return;
    };
    if let Some(rest) = key.strip_suffix(tid) {
        match rest {
            "thread_context_start:" => active_kv.context_start_pin = Some(value),
            "thread_pinned_nodes:" => active_kv.pinned_node_ids = decode_pinned_ids(&value),
            "thread_spend_limit:" => {
                if let Ok(limit) = value.trim().parse::<i64>() {
                    active_kv.spend_limit_micros = Some(limit);
                }
            }
            "thread_reply_prefill:" => active_kv.reply_prefill = Some(value),
            "thread_excluded:" => active_kv.excluded_json = Some(value),
            "thread_goal:" => active_kv.goal_json = Some(value),
            "thread_persistent:" => {
                active_kv.persistent_override = parse_persistent_override(&value);
            }
            _ => {}
        }
    }
}

fn apply_batched_row(
    row: &Row<'_>,
    out: &mut BatchedBootRaw,
    saw_meta: &mut bool,
) -> rusqlite::Result<()> {
    let tag: i64 = row.get(0)?;
    match tag {
        ROW_TAG_META => {
            *saw_meta = true;
            out.health.schema_version = row.get(1)?;
            out.health.wal_mode_active = col_str(row, 2)?.eq_ignore_ascii_case("wal");
            out.latest_cursor = u64::try_from(row.get::<_, i64>(3)?).unwrap_or(0);
            out.active_draft = row.get(4)?;
            out.active_has_branch_folds = row.get::<_, i64>(5)? != 0;
        }
        ROW_TAG_THREAD => out.threads.push(map_batched_thread(row)?),
        ROW_TAG_PROVIDER => out.providers.push(map_batched_provider(row)?),
        ROW_TAG_ASSISTANT => out.assistants.push(map_batched_assistant(row)?),
        ROW_TAG_KV => {
            let key = col_str(row, 1)?;
            let value: String = row.get(2)?;
            let active_tid = out.threads.first().map(|t| t.id.as_str());
            apply_kv_entry(
                key,
                value,
                active_tid,
                &mut out.ui_prefs_raw,
                &mut out.default_models_raw,
                &mut out.settings_raw,
                &mut out.active_kv,
            );
        }
        ROW_TAG_NODE => {
            if out.active_nodes.is_empty() {
                out.active_history_rev = row.get(7)?;
            }
            let active_tid = out.threads.first().map_or("", |t| t.id.as_str());
            out.active_nodes.push(map_batched_node(row, active_tid)?);
        }
        _ => {
            return Err(rusqlite::Error::InvalidColumnType(
                0,
                tag.to_string(),
                rusqlite::types::Type::Integer,
            ));
        }
    }
    Ok(())
}

pub(crate) fn query_boot_snapshot_batched_on(
    conn: &Connection,
    node_window_limit: usize,
) -> BistreResult<BatchedBootRaw> {
    let thread_probe = i64::try_from(BOOT_THREADS_PAGE_SIZE + 1).unwrap_or(21);
    let clamped_nodes = node_window_limit.clamp(1, MAX_BOOT_NODE_WINDOW_LIMIT);
    let node_probe = i64::try_from(clamped_nodes.saturating_add(1)).unwrap_or(i64::MAX);

    let mut out = BatchedBootRaw {
        health: StorageHealth {
            schema_version: 0,
            wal_mode_active: false,
            thread_count: 0,
            node_count: 0,
        },
        latest_cursor: 0,
        threads: Vec::with_capacity(BOOT_THREADS_PAGE_SIZE + 1),
        has_more_threads: false,
        providers: Vec::with_capacity(8),
        assistants: Vec::with_capacity(4),
        ui_prefs_raw: None,
        default_models_raw: None,
        settings_raw: None,
        active_nodes: Vec::with_capacity(clamped_nodes.min(512).saturating_add(1)),
        active_has_earlier: false,
        active_history_rev: 0,
        active_draft: None,
        active_has_branch_folds: false,
        active_kv: ThreadKvExtras::default(),
    };
    let mut saw_meta = false;

    #[cfg(test)]
    crate::query_util::record_sql_for_test(BATCHED_BOOT_SNAPSHOT_SQL);
    let mut stmt = conn
        .prepare_cached(BATCHED_BOOT_SNAPSHOT_SQL)
        .map_err(map_sqlite_err)?;
    let mut rows = stmt
        .query(params![
            thread_probe,
            KV_UI_PREFS_KEY,
            KV_DEFAULT_MODELS_KEY,
            KV_APP_SETTINGS_KEY,
            node_probe,
        ])
        .map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        apply_batched_row(row, &mut out, &mut saw_meta).map_err(map_sqlite_err)?;
    }

    if !saw_meta {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            "boot_snapshot_missing_meta",
        ));
    }

    out.has_more_threads = out.threads.len() > BOOT_THREADS_PAGE_SIZE;
    out.threads.truncate(BOOT_THREADS_PAGE_SIZE);
    out.providers.sort_by_key(|p| p.created_at_ms);
    out.assistants.sort_by(|a, b| {
        b.is_builtin
            .cmp(&a.is_builtin)
            .then(a.created_at_ms.cmp(&b.created_at_ms))
    });
    out.active_has_earlier = out.active_nodes.len() > clamped_nodes;
    out.active_nodes.truncate(clamped_nodes);
    out.active_nodes.reverse();
    Ok(out)
}

#[cfg(test)]
mod tests {
    use rusqlite::{StatementStatus, params};
    use tempfile::tempdir;

    use super::*;
    use crate::{ImportedNodeInput, ImportedThreadInput, StorageHandle};

    type TestResult = Result<(), Box<dyn std::error::Error>>;

    #[test]
    fn batched_boot_snapshot_query_plan_and_empty_db() -> TestResult {
        let dir = tempdir()?;
        let storage = StorageHandle::open_test_ephemeral(dir.path().join("plan.sqlite"))?;
        let conn = storage.open_reader()?;
        let empty = query_boot_snapshot_batched_on(&conn, 50)?;
        assert_eq!(empty.threads.len(), 0);
        assert_eq!(empty.active_nodes.len(), 0);
        assert_eq!(empty.active_history_rev, 0);

        let mut nodes = Vec::with_capacity(64);
        let mut prev = None;
        for i in 0..64_usize {
            let oid = format!("n-{i:04}");
            let role = if i % 2 == 0 {
                NodeRole::User
            } else {
                NodeRole::Assistant
            };
            nodes.push(ImportedNodeInput {
                old_id: oid.clone(),
                parent_old_id: prev,
                role,
                content: format!("Turn {i}: sample boot snapshot body"),
                provider_meta_json: None,
            });
            prev = Some(oid);
        }
        storage.import_threads_atomic(vec![ImportedThreadInput {
            title: "Plan 64".to_owned(),
            mode: ThreadMode::Act,
            topic: "general".to_owned(),
            is_pinned: false,
            active_head_old_id: prev,
            nodes,
        }])?;

        let args = params![
            21_i64,
            KV_UI_PREFS_KEY,
            KV_DEFAULT_MODELS_KEY,
            KV_APP_SETTINGS_KEY,
            65_i64,
        ];
        let mut explain =
            conn.prepare(&format!("EXPLAIN QUERY PLAN {BATCHED_BOOT_SNAPSHOT_SQL}"))?;
        let plan: Vec<String> = explain
            .query_map(args, |r| r.get(3))?
            .collect::<Result<Vec<_>, _>>()?;
        for table in ["nodes", "threads", "kv_meta"] {
            let (exact, prefix) = (format!("SCAN {table}"), format!("SCAN {table} "));
            assert!(
                !plan.iter().any(|l| {
                    !l.contains("USING COVERING INDEX")
                        && !l.contains("USING INDEX")
                        && !l.contains("VIRTUAL TABLE INDEX")
                        && (l == &exact || l.starts_with(&prefix))
                }),
                "batched boot snapshot scanned {table}: {plan:?}"
            );
        }
        let mut stmt = conn.prepare_cached(BATCHED_BOOT_SNAPSHOT_SQL)?;
        assert!(stmt.query_map(args, |r| r.get::<_, i64>(0))?.count() >= 66);
        assert_eq!(stmt.get_status(StatementStatus::Sort), 0);

        let raw = query_boot_snapshot_batched_on(&conn, 64)?;
        assert_eq!(raw.threads.len(), 1);
        assert_eq!(raw.active_nodes.len(), 64);
        assert!(!raw.active_has_earlier);
        assert!(raw.active_history_rev >= 64);
        Ok(())
    }
}
