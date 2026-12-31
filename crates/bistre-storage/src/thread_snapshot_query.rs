//! Single-statement batched SQLite query for `load_thread_snapshot`.
//!
//! Replaces sequential per-table reads inside `load_thread_snapshot_on` with one
//! CTE plus `UNION ALL` round-trip over the shared `BEGIN DEFERRED` snapshot.

use bistre_protocol::{
    BackgroundTaskRecord, BackgroundTaskStatus, BistreError, BistreResult, CheckpointMetadata,
    DiagnosticKey, NodeRecord, NodeRole, SteeringLane, SteeringMessage, TodoItemRecord,
    TodoProofLink, TodoStatus,
};
use rusqlite::{Connection, Row, params};

use crate::durability::map_sqlite_err;
use crate::thread_snapshot::{ThreadKvExtras, apply_thread_kv_entry};

const MAX_THREAD_NODE_WINDOW_LIMIT: usize = 10_000;

const ROW_TAG_META: i64 = 0;
const ROW_TAG_NODE: i64 = 1;
const ROW_TAG_KV: i64 = 2;
const ROW_TAG_STEERING: i64 = 3;
const ROW_TAG_CHECKPOINT: i64 = 4;
const ROW_TAG_GROUNDING_HIT: i64 = 5;
const ROW_TAG_TODO: i64 = 6;
const ROW_TAG_FILE_NODE: i64 = 7;
const ROW_TAG_BG_TASK: i64 = 8;

pub(crate) const BATCHED_THREAD_SNAPSHOT_SQL: &str = "\
WITH target_thread AS NOT MATERIALIZED ( \
  SELECT CAST(?1 AS TEXT) AS id \
) \
SELECT 0, \
       (SELECT active_head_node_id FROM threads WHERE id = CAST(?1 AS TEXT)), \
       (SELECT text FROM drafts WHERE thread_id = CAST(?1 AS TEXT)), \
       CASE WHEN EXISTS(SELECT 1 FROM nodes WHERE thread_id = CAST(?1 AS TEXT) AND kind = 'branch_fold') THEN 1 ELSE 0 END, \
       NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
UNION ALL \
SELECT 1, \
       id, parent_id, role, content, provider_meta_json, created_at_ms, rowid, \
       NULL, NULL, NULL, NULL \
FROM ( \
  SELECT id, parent_id, role, content, provider_meta_json, created_at_ms, rowid \
  FROM nodes \
  WHERE thread_id = CAST(?1 AS TEXT) \
  ORDER BY rowid DESC \
  LIMIT CAST(?2 AS INTEGER) \
) \
UNION ALL \
SELECT 2, \
       kv_meta.key, kv_meta.value, \
       NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
FROM target_thread \
JOIN kv_meta ON kv_meta.key IN ( \
  'thread_context_start:' || target_thread.id, \
  'thread_pinned_nodes:' || target_thread.id, \
  'thread_spend_limit:' || target_thread.id, \
  'thread_reply_prefill:' || target_thread.id, \
  'thread_excluded:' || target_thread.id, \
  'thread_goal:' || target_thread.id, \
  'thread_persistent:' || target_thread.id \
) \
UNION ALL \
SELECT 3, \
       id, run_id, content, attachments_json, status, lane, created_at_ms, rowid, \
       NULL, NULL, NULL \
FROM steering_queue \
WHERE thread_id = CAST(?1 AS TEXT) AND status = 'pending' \
UNION ALL \
SELECT 4, \
       id, run_id, node_id, file_path, before_blake3, after_blake3, pre_image_bytes, created_at_ms, \
       NULL, NULL, NULL \
FROM ( \
  SELECT id, run_id, node_id, file_path, before_blake3, after_blake3, \
         COALESCE(length(pre_image_blob), 0) AS pre_image_bytes, created_at_ms \
  FROM workspace_checkpoints \
  WHERE thread_id = CAST(?1 AS TEXT) \
  ORDER BY created_at_ms DESC \
  LIMIT CAST(?3 AS INTEGER) \
) \
UNION ALL \
SELECT 5, \
       rowid, role, \
       NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL, NULL \
FROM nodes \
WHERE thread_id = CAST(?1 AS TEXT) \
  AND ((role = 'assistant' AND instr(provider_meta_json, '\"grounding\"') > 0) \
    OR (role = 'tool' AND (instr(provider_meta_json, '\"web_fetch\"') > 0 OR instr(provider_meta_json, '\"web_search\"') > 0))) \
UNION ALL \
SELECT 6, \
       id, title, details, status, priority, position, created_at_node_id, completed_at_node_id, \
       proof_links_json, created_at_ms, updated_at_ms \
FROM todo_items \
WHERE thread_id = CAST(?1 AS TEXT) \
UNION ALL \
SELECT 7, \
       id, parent_id, role, provider_meta_json, created_at_ms, \
       NULL, NULL, NULL, NULL, NULL, NULL \
FROM ( \
  SELECT id, parent_id, role, provider_meta_json, created_at_ms \
  FROM nodes \
  WHERE thread_id = CAST(?1 AS TEXT) AND instr(provider_meta_json, '\"attachments\"') > 0 \
  ORDER BY rowid DESC \
  LIMIT CAST(?4 AS INTEGER) \
) \
UNION ALL \
SELECT 8, \
       id, run_id, label, command, status, is_daemon, exit_code, \
       output_tail, output_overflow_path, started_at_ms, finished_at_ms \
FROM ( \
  SELECT id, run_id, label, command, status, is_daemon, exit_code, \
         output_tail, output_overflow_path, started_at_ms, finished_at_ms \
  FROM background_tasks \
  WHERE thread_id = CAST(?1 AS TEXT) \
  ORDER BY started_at_ms DESC \
  LIMIT CAST(?5 AS INTEGER) \
)";

pub(crate) struct BatchedThreadRaw {
    pub(crate) active_head_node_id: Option<String>,
    pub(crate) draft: Option<String>,
    pub(crate) has_branch_folds: bool,
    pub(crate) nodes: Vec<NodeRecord>,
    pub(crate) has_earlier: bool,
    pub(crate) history_rev: i64,
    pub(crate) kv: ThreadKvExtras,
    pub(crate) pending_steering: Vec<SteeringMessage>,
    pub(crate) checkpoints: Vec<CheckpointMetadata>,
    pub(crate) grounding_hits: Vec<(i64, NodeRole)>,
    pub(crate) todos: Vec<TodoItemRecord>,
    pub(crate) chat_file_nodes: Vec<NodeRecord>,
    pub(crate) background_tasks: Vec<BackgroundTaskRecord>,
}

fn col_str<'a>(row: &'a Row<'_>, idx: usize) -> rusqlite::Result<&'a str> {
    row.get_ref(idx)?.as_str().map_err(|err| {
        rusqlite::Error::FromSqlConversionFailure(idx, rusqlite::types::Type::Text, Box::new(err))
    })
}

fn map_batched_node(row: &Row<'_>, tid: &str) -> rusqlite::Result<NodeRecord> {
    Ok(NodeRecord {
        id: row.get(1)?,
        thread_id: tid.to_owned(),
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

fn map_batched_steering(row: &Row<'_>, tid: &str) -> rusqlite::Result<(i64, SteeringMessage)> {
    let msg = SteeringMessage {
        id: row.get(1)?,
        thread_id: tid.to_owned(),
        run_id: row.get(2)?,
        content: row.get(3)?,
        attachments_json: row.get(4)?,
        status: row.get(5)?,
        lane: crate::query_util::parse_sql_enum(
            6,
            col_str(row, 6)?,
            SteeringLane::try_parse,
            "steering_lane",
        )?,
        created_at_ms: row.get(7)?,
    };
    let rowid: i64 = row.get(8)?;
    Ok((rowid, msg))
}

fn map_batched_checkpoint(row: &Row<'_>, tid: &str) -> rusqlite::Result<CheckpointMetadata> {
    Ok(CheckpointMetadata {
        id: row.get(1)?,
        thread_id: tid.to_owned(),
        run_id: row.get(2)?,
        node_id: row.get(3)?,
        file_path: row.get(4)?,
        before_blake3: row.get(5)?,
        after_blake3: row.get(6)?,
        pre_image_bytes: u64::try_from(row.get::<_, i64>(7)?).unwrap_or(0),
        created_at_ms: row.get(8)?,
    })
}

fn map_batched_todo(row: &Row<'_>, tid: &str) -> rusqlite::Result<TodoItemRecord> {
    let status_raw = col_str(row, 4)?;
    let priority_raw: i64 = row.get(5)?;
    let proof_raw = col_str(row, 9)?;
    let proof_links: Vec<TodoProofLink> = serde_json::from_str(proof_raw).map_err(|err| {
        rusqlite::Error::FromSqlConversionFailure(9, rusqlite::types::Type::Text, Box::new(err))
    })?;
    Ok(TodoItemRecord {
        id: row.get(1)?,
        thread_id: tid.to_owned(),
        title: row.get(2)?,
        details: row.get(3)?,
        status: TodoStatus::parse(status_raw),
        priority: u8::try_from(priority_raw.clamp(0, i64::from(u8::MAX))).unwrap_or(0),
        position: row.get(6)?,
        created_at_node_id: row.get(7)?,
        completed_at_node_id: row.get(8)?,
        proof_links,
        created_at_ms: row.get(10)?,
        updated_at_ms: row.get(11)?,
    })
}

fn map_batched_file_node(row: &Row<'_>, tid: &str) -> rusqlite::Result<NodeRecord> {
    Ok(NodeRecord {
        id: row.get(1)?,
        thread_id: tid.to_owned(),
        parent_id: row.get(2)?,
        role: crate::query_util::parse_sql_enum(
            3,
            col_str(row, 3)?,
            NodeRole::try_parse,
            "node_role",
        )?,
        content: String::new(),
        provider_meta_json: row.get(4)?,
        created_at_ms: row.get(5)?,
    })
}

fn map_batched_bg_task(row: &Row<'_>, tid: &str) -> rusqlite::Result<BackgroundTaskRecord> {
    let is_daemon_raw: i64 = row.get(6)?;
    Ok(BackgroundTaskRecord {
        id: row.get(1)?,
        thread_id: tid.to_owned(),
        run_id: row.get(2)?,
        label: row.get(3)?,
        command: row.get(4)?,
        status: crate::query_util::parse_sql_enum(
            5,
            col_str(row, 5)?,
            BackgroundTaskStatus::try_parse,
            "background_task_status",
        )?,
        is_daemon: is_daemon_raw != 0,
        exit_code: row.get(7)?,
        output_tail: row.get(8)?,
        output_overflow_path: row.get(9)?,
        started_at_ms: row.get(10)?,
        finished_at_ms: row.get(11)?,
    })
}

fn apply_batched_row(
    row: &Row<'_>,
    tid: &str,
    out: &mut BatchedThreadRaw,
    steering_rows: &mut Vec<(i64, SteeringMessage)>,
    saw_meta: &mut bool,
) -> rusqlite::Result<()> {
    let tag: i64 = row.get(0)?;
    match tag {
        ROW_TAG_META => {
            *saw_meta = true;
            out.active_head_node_id = row.get(1)?;
            out.draft = row.get(2)?;
            out.has_branch_folds = row.get::<_, i64>(3)? != 0;
        }
        ROW_TAG_NODE => {
            if out.nodes.is_empty() {
                out.history_rev = row.get(7)?;
            }
            out.nodes.push(map_batched_node(row, tid)?);
        }
        ROW_TAG_KV => {
            let key = col_str(row, 1)?;
            let value: String = row.get(2)?;
            apply_thread_kv_entry(key, value, tid, &mut out.kv);
        }
        ROW_TAG_STEERING => steering_rows.push(map_batched_steering(row, tid)?),
        ROW_TAG_CHECKPOINT => out.checkpoints.push(map_batched_checkpoint(row, tid)?),
        ROW_TAG_GROUNDING_HIT => {
            let rowid: i64 = row.get(1)?;
            let role = crate::query_util::parse_sql_enum(
                2,
                col_str(row, 2)?,
                NodeRole::try_parse,
                "node_role",
            )?;
            out.grounding_hits.push((rowid, role));
        }
        ROW_TAG_TODO => out.todos.push(map_batched_todo(row, tid)?),
        ROW_TAG_FILE_NODE => out.chat_file_nodes.push(map_batched_file_node(row, tid)?),
        ROW_TAG_BG_TASK => out.background_tasks.push(map_batched_bg_task(row, tid)?),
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

pub(crate) fn query_thread_snapshot_batched_on(
    conn: &Connection,
    tid: &str,
    node_window_limit: usize,
    checkpoint_limit: u32,
    file_node_limit: usize,
    bg_task_limit: usize,
) -> BistreResult<BatchedThreadRaw> {
    let clamped_nodes = node_window_limit.clamp(1, MAX_THREAD_NODE_WINDOW_LIMIT);
    let node_probe = i64::try_from(clamped_nodes.saturating_add(1)).unwrap_or(i64::MAX);
    let cp_limit = i64::from(checkpoint_limit.clamp(1, 500));
    let file_limit = i64::try_from(file_node_limit.clamp(1, 500)).unwrap_or(500);
    let bg_limit = i64::try_from(bg_task_limit.clamp(1, 200)).unwrap_or(50);

    let mut out = BatchedThreadRaw {
        active_head_node_id: None,
        draft: None,
        has_branch_folds: false,
        nodes: Vec::with_capacity(clamped_nodes.min(512).saturating_add(1)),
        has_earlier: false,
        history_rev: 0,
        kv: ThreadKvExtras::default(),
        pending_steering: Vec::new(),
        checkpoints: Vec::new(),
        grounding_hits: Vec::new(),
        todos: Vec::new(),
        chat_file_nodes: Vec::new(),
        background_tasks: Vec::new(),
    };
    let mut steering_rows = Vec::new();
    let mut saw_meta = false;

    #[cfg(test)]
    crate::query_util::record_sql_for_test(BATCHED_THREAD_SNAPSHOT_SQL);
    let mut stmt = conn
        .prepare_cached(BATCHED_THREAD_SNAPSHOT_SQL)
        .map_err(map_sqlite_err)?;
    let mut rows = stmt
        .query(params![tid, node_probe, cp_limit, file_limit, bg_limit])
        .map_err(map_sqlite_err)?;
    while let Some(row) = rows.next().map_err(map_sqlite_err)? {
        apply_batched_row(row, tid, &mut out, &mut steering_rows, &mut saw_meta)
            .map_err(map_sqlite_err)?;
    }

    if !saw_meta {
        return Err(BistreError::with_detail(
            DiagnosticKey::StorageIoError,
            "thread_snapshot_missing_meta",
        ));
    }

    out.has_earlier = out.nodes.len() > clamped_nodes;
    out.nodes.truncate(clamped_nodes);
    out.nodes.reverse();

    steering_rows.sort_by_key(|(rowid, msg)| (msg.created_at_ms, *rowid));
    out.pending_steering = steering_rows.into_iter().map(|(_, msg)| msg).collect();
    out.grounding_hits.sort_by_key(|&(rowid, _)| rowid);
    out.todos.sort_by(|a, b| {
        a.position
            .cmp(&b.position)
            .then(a.created_at_ms.cmp(&b.created_at_ms))
            .then(a.id.cmp(&b.id))
    });
    Ok(out)
}
