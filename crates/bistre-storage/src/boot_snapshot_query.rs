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
use crate::thread_snapshot::{ThreadKvExtras, decode_pinned_ids};
use crate::{KV_APP_SETTINGS_KEY, StorageHealth, opt_i64_to_u32};

const MAX_BOOT_NODE_WINDOW_LIMIT: usize = 10_000;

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
SELECT 'meta', \
       (SELECT user_version FROM pragma_user_version), \
       (SELECT journal_mode FROM pragma_journal_mode), \
       COALESCE((SELECT MAX(cursor) FROM engine_events_log), 0), \
       COALESCE((SELECT MAX(rowid) FROM nodes WHERE thread_id = (SELECT id FROM active_tid)), 0), \
       (SELECT text FROM drafts WHERE thread_id = (SELECT id FROM active_tid)), \
       CASE WHEN EXISTS(SELECT 1 FROM nodes WHERE thread_id = (SELECT id FROM active_tid) AND kind = 'branch_fold') THEN 1 ELSE 0 END, \
       NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
UNION ALL \
SELECT 'thread', \
       id, workspace_id, title, mode, topic, assistant_id, is_pinned, \
       active_head_node_id, provider_id_override, model_id_override, \
       system_prompt_override, temperature_milli, max_output_tokens, \
       top_p_milli, created_at_ms, updated_at_ms \
FROM top_threads \
UNION ALL \
SELECT 'provider', \
       id, name, dialect, base_url, default_model, key_hint, is_enabled, \
       is_builtin, use_server_state_cache, icon_slug, custom_icon_path, \
       created_at_ms, updated_at_ms, NULL, NULL, NULL \
FROM providers \
UNION ALL \
SELECT 'assistant', \
       id, name, role_subtitle, system_prompt, default_mode, badge_code, \
       icon_slug, default_provider_id, default_model_id, temperature_milli, \
       max_output_tokens, top_p_milli, is_builtin, created_at_ms, NULL, NULL \
FROM assistants \
UNION ALL \
SELECT 'kv', \
       key, value, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
FROM kv_meta \
WHERE key IN ( \
  ?2, ?3, ?4, \
  'thread_context_start:' || (SELECT id FROM active_tid), \
  'thread_pinned_nodes:' || (SELECT id FROM active_tid), \
  'thread_spend_limit:' || (SELECT id FROM active_tid), \
  'thread_reply_prefill:' || (SELECT id FROM active_tid), \
  'thread_excluded:' || (SELECT id FROM active_tid), \
  'thread_goal:' || (SELECT id FROM active_tid), \
  'thread_persistent:' || (SELECT id FROM active_tid) \
) \
UNION ALL \
SELECT 'node', \
       id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms, \
       NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
FROM ( \
  SELECT id, thread_id, parent_id, role, content, provider_meta_json, created_at_ms \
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

enum BootRow {
    Meta {
        schema_version: u32,
        journal_mode: String,
        latest_cursor: i64,
        history_rev: i64,
        draft: Option<String>,
        has_branch_folds: bool,
    },
    Thread(Box<ThreadSummary>),
    Provider(Box<ProviderProfile>),
    Assistant(Box<AssistantRecord>),
    Kv(String, String),
    Node(Box<NodeRecord>),
}

fn map_batched_thread(row: &Row<'_>) -> rusqlite::Result<ThreadSummary> {
    Ok(ThreadSummary {
        id: row.get(1)?,
        workspace_id: row.get(2)?,
        title: row.get(3)?,
        mode: crate::query_util::parse_sql_enum(
            4,
            &row.get::<_, String>(4)?,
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
    let dialect = ProviderDialect::parse(&row.get::<_, String>(3)?);
    let key_hint: String = row.get(6)?;
    let icon_slug_raw: String = row.get(10)?;
    let icon_slug = if icon_slug_raw.trim().is_empty() {
        dialect.default_icon_slug().to_owned()
    } else {
        icon_slug_raw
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
            &row.get::<_, String>(5)?,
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

fn map_batched_node(row: &Row<'_>) -> rusqlite::Result<NodeRecord> {
    Ok(NodeRecord {
        id: row.get(1)?,
        thread_id: row.get(2)?,
        parent_id: row.get(3)?,
        role: crate::query_util::parse_sql_enum(
            4,
            &row.get::<_, String>(4)?,
            NodeRole::try_parse,
            "node_role",
        )?,
        content: row.get(5)?,
        provider_meta_json: row.get(6)?,
        created_at_ms: row.get(7)?,
    })
}

fn map_boot_row(row: &Row<'_>) -> rusqlite::Result<BootRow> {
    let tag: String = row.get(0)?;
    match tag.as_str() {
        "meta" => Ok(BootRow::Meta {
            schema_version: row.get(1)?,
            journal_mode: row.get(2)?,
            latest_cursor: row.get(3)?,
            history_rev: row.get(4)?,
            draft: row.get(5)?,
            has_branch_folds: row.get::<_, i64>(6)? != 0,
        }),
        "thread" => Ok(BootRow::Thread(Box::new(map_batched_thread(row)?))),
        "provider" => Ok(BootRow::Provider(Box::new(map_batched_provider(row)?))),
        "assistant" => Ok(BootRow::Assistant(Box::new(map_batched_assistant(row)?))),
        "kv" => Ok(BootRow::Kv(row.get(1)?, row.get(2)?)),
        "node" => Ok(BootRow::Node(Box::new(map_batched_node(row)?))),
        _ => Err(rusqlite::Error::InvalidColumnType(
            0,
            tag,
            rusqlite::types::Type::Text,
        )),
    }
}

fn parse_persistent_override(raw: &str) -> Option<bool> {
    match raw.trim() {
        "1" | "true" => Some(true),
        "0" | "false" => Some(false),
        _ => None,
    }
}

fn apply_kv_entry(key: &str, value: String, active_tid: Option<&str>, raw: &mut BatchedBootRaw) {
    match key {
        KV_UI_PREFS_KEY => {
            raw.ui_prefs_raw = Some(value);
            return;
        }
        KV_DEFAULT_MODELS_KEY => {
            raw.default_models_raw = Some(value);
            return;
        }
        KV_APP_SETTINGS_KEY => {
            raw.settings_raw = Some(value);
            return;
        }
        _ => {}
    }
    let Some(tid) = active_tid else {
        return;
    };
    if let Some(rest) = key.strip_suffix(tid) {
        match rest {
            "thread_context_start:" => raw.active_kv.context_start_pin = Some(value),
            "thread_pinned_nodes:" => raw.active_kv.pinned_node_ids = decode_pinned_ids(&value),
            "thread_spend_limit:" => {
                if let Ok(limit) = value.trim().parse::<i64>() {
                    raw.active_kv.spend_limit_micros = Some(limit);
                }
            }
            "thread_reply_prefill:" => raw.active_kv.reply_prefill = Some(value),
            "thread_excluded:" => raw.active_kv.excluded_json = Some(value),
            "thread_goal:" => raw.active_kv.goal_json = Some(value),
            "thread_persistent:" => {
                raw.active_kv.persistent_override = parse_persistent_override(&value);
            }
            _ => {}
        }
    }
}

pub(crate) fn query_boot_snapshot_batched_on(
    conn: &Connection,
    node_window_limit: usize,
) -> BistreResult<BatchedBootRaw> {
    let thread_probe = i64::try_from(BOOT_THREADS_PAGE_SIZE + 1).unwrap_or(21);
    let clamped_nodes = node_window_limit.clamp(1, MAX_BOOT_NODE_WINDOW_LIMIT);
    let node_probe = i64::try_from(clamped_nodes.saturating_add(1)).unwrap_or(i64::MAX);
    let rows = crate::query_all(
        conn,
        BATCHED_BOOT_SNAPSHOT_SQL,
        params![
            thread_probe,
            KV_UI_PREFS_KEY,
            KV_DEFAULT_MODELS_KEY,
            KV_APP_SETTINGS_KEY,
            node_probe,
        ],
        map_boot_row,
    )?;

    let mut out = BatchedBootRaw {
        health: StorageHealth {
            schema_version: 0,
            wal_mode_active: false,
            thread_count: 0,
            node_count: 0,
        },
        latest_cursor: 0,
        threads: Vec::new(),
        has_more_threads: false,
        providers: Vec::new(),
        assistants: Vec::new(),
        ui_prefs_raw: None,
        default_models_raw: None,
        settings_raw: None,
        active_nodes: Vec::new(),
        active_has_earlier: false,
        active_history_rev: 0,
        active_draft: None,
        active_has_branch_folds: false,
        active_kv: ThreadKvExtras::default(),
    };
    let mut saw_meta = false;
    let mut kv_pairs = Vec::new();
    for row in rows {
        match row {
            BootRow::Meta {
                schema_version,
                journal_mode,
                latest_cursor,
                history_rev,
                draft,
                has_branch_folds,
            } => {
                saw_meta = true;
                out.health.schema_version = schema_version;
                out.health.wal_mode_active = journal_mode.eq_ignore_ascii_case("wal");
                out.latest_cursor = u64::try_from(latest_cursor).unwrap_or(0);
                out.active_history_rev = history_rev;
                out.active_draft = draft;
                out.active_has_branch_folds = has_branch_folds;
            }
            BootRow::Thread(t) => out.threads.push(*t),
            BootRow::Provider(p) => out.providers.push(*p),
            BootRow::Assistant(a) => out.assistants.push(*a),
            BootRow::Kv(k, v) => kv_pairs.push((k, v)),
            BootRow::Node(n) => out.active_nodes.push(*n),
        }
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

    let active_tid = out.threads.first().map(|t| t.id.clone());
    for (k, v) in kv_pairs {
        apply_kv_entry(&k, v, active_tid.as_deref(), &mut out);
    }
    Ok(out)
}
