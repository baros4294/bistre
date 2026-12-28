//! Single-transaction thread snapshot loader (`load_thread_snapshot`) mirroring `load_boot_snapshot`.
//!
//! Reads the active node window, branch folds, spend, history revision, steering queue, checkpoints,
//! draft, batched KV extras, pinned nodes, grounding candidates, todos, file-bearing nodes,
//! background tasks, and optional secondary panel payloads inside ONE `BEGIN DEFERRED` snapshot.

use std::collections::HashSet;

use bistre_protocol::{
    BackgroundTaskRecord, BistreResult, CheckpointMetadata, DagNode, NodeRecord, SearchHit,
    SearchNodesFilter, SteeringMessage, ThreadNodeSummary, ThreadSnapshotRequest, TodoItemRecord,
    TreeOutlineNode,
};
use rusqlite::{Connection, params};

use crate::StorageHandle;
use crate::bg_tasks::list_background_tasks_on;
use crate::boot_snapshot::load_draft_on;
use crate::grounding_queries::list_grounding_candidate_nodes_on;
use crate::node_lookup::{
    SnapshotConn, align_turn_boundary_on, load_active_branch_folds_on, with_deferred_snapshot,
};
use crate::steering_repo::pending_steering_on;
use crate::thread_queries::{
    list_checkpoints_metadata_on, list_nodes_window_on, list_pinned_nodes_by_ids_on,
    list_thread_summary_on, list_tree_outline_on,
};
use crate::thread_repo::{list_nodes_with_files_on, thread_history_rev_on};
use crate::todo_repo::list_todos_for_branch_on;
use crate::wallet_repo::thread_spend_micros_on;

const DEFAULT_SNAPSHOT_CHECKPOINT_LIMIT: u32 = 50;
const DEFAULT_SNAPSHOT_BG_TASK_LIMIT: usize = 50;
const DEFAULT_SNAPSHOT_FILE_NODE_LIMIT: usize = 500;
const DEFAULT_SNAPSHOT_SEARCH_LIMIT: u32 = 200;
const MAX_SNAPSHOT_PINNED_IDS: usize = 512;

/// Consistent single-snapshot raw thread payload returned by `StorageHandle::load_thread_snapshot`.
#[derive(Debug, Clone)]
pub struct StorageThreadSnapshot {
    pub thread_id: String,
    pub nodes: Vec<NodeRecord>,
    pub has_earlier_nodes: bool,
    pub branch_folds: Vec<DagNode>,
    pub thread_spend_micros: Option<i64>,
    pub history_rev: i64,
    pub pending_steering: Vec<SteeringMessage>,
    pub context_start_pin: Option<String>,
    pub checkpoints: Vec<CheckpointMetadata>,
    pub draft: Option<String>,
    pub pinned_node_ids: Vec<String>,
    pub pinned_nodes: Vec<NodeRecord>,
    pub reply_prefill: Option<String>,
    pub spend_limit_micros: Option<i64>,
    pub excluded_json: Option<String>,
    pub goal_json: Option<String>,
    pub persistent_override: Option<bool>,
    pub grounding_candidate_nodes: Vec<NodeRecord>,
    pub todos: Vec<TodoItemRecord>,
    pub chat_file_nodes: Vec<NodeRecord>,
    pub background_tasks: Vec<BackgroundTaskRecord>,
    pub thread_summary: Option<ThreadNodeSummary>,
    pub tree_outline: Option<Vec<TreeOutlineNode>>,
    pub search_hits: Option<Vec<SearchHit>>,
}

#[derive(Default)]
pub(crate) struct ThreadKvExtras {
    pub(crate) context_start_pin: Option<String>,
    pub(crate) pinned_node_ids: Vec<String>,
    pub(crate) reply_prefill: Option<String>,
    pub(crate) spend_limit_micros: Option<i64>,
    pub(crate) excluded_json: Option<String>,
    pub(crate) goal_json: Option<String>,
    pub(crate) persistent_override: Option<bool>,
}

pub(crate) fn decode_pinned_ids(raw: &str) -> Vec<String> {
    let Ok(ids) = serde_json::from_str::<Vec<String>>(raw) else {
        tracing::warn!("malformed thread_pinned_nodes json ignored in snapshot");
        return Vec::new();
    };
    let mut seen = HashSet::new();
    ids.into_iter()
        .map(|s| s.trim().to_owned())
        .filter(|s| !s.is_empty() && seen.insert(s.clone()))
        .take(MAX_SNAPSHOT_PINNED_IDS)
        .collect()
}

fn parse_persistent_override(raw: &str) -> Option<bool> {
    match raw.trim() {
        "1" | "true" => Some(true),
        "0" | "false" => Some(false),
        _ => None,
    }
}

pub(crate) fn load_thread_kv_extras_on(
    conn: &Connection,
    thread_id: &str,
) -> BistreResult<ThreadKvExtras> {
    let k_ctx = format!("thread_context_start:{thread_id}");
    let k_pins = format!("thread_pinned_nodes:{thread_id}");
    let k_limit = format!("thread_spend_limit:{thread_id}");
    let k_prefill = format!("thread_reply_prefill:{thread_id}");
    let k_excl = format!("thread_excluded:{thread_id}");
    let k_goal = format!("thread_goal:{thread_id}");
    let k_persist = format!("thread_persistent:{thread_id}");
    let rows = crate::query_all(
        conn,
        "SELECT key, value FROM kv_meta WHERE key IN (?1, ?2, ?3, ?4, ?5, ?6, ?7)",
        params![
            &k_ctx, &k_pins, &k_limit, &k_prefill, &k_excl, &k_goal, &k_persist
        ],
        |row| Ok((row.get::<_, String>(0)?, row.get::<_, String>(1)?)),
    )?;
    let mut out = ThreadKvExtras::default();
    for (k, v) in rows {
        if k == k_ctx {
            out.context_start_pin = Some(v);
        } else if k == k_pins {
            out.pinned_node_ids = decode_pinned_ids(&v);
        } else if k == k_limit {
            if let Ok(limit) = v.trim().parse::<i64>() {
                out.spend_limit_micros = Some(limit);
            }
        } else if k == k_prefill {
            out.reply_prefill = Some(v);
        } else if k == k_excl {
            out.excluded_json = Some(v);
        } else if k == k_goal {
            out.goal_json = Some(v);
        } else if k == k_persist {
            out.persistent_override = parse_persistent_override(&v);
        }
    }
    Ok(out)
}

pub(crate) fn load_thread_snapshot_on(
    storage: &StorageHandle,
    conn: SnapshotConn<'_>,
    req: &ThreadSnapshotRequest,
) -> BistreResult<StorageThreadSnapshot> {
    let tid = req.thread_id.as_str();
    let (mut nodes, mut has_earlier) =
        list_nodes_window_on(&conn, tid, None, req.node_window_limit)?;
    align_turn_boundary_on(&conn, tid, &mut nodes, &mut has_earlier)?;
    let branch_folds = load_active_branch_folds_on(conn, tid, None, &nodes)?;
    let thread_spend_micros = if has_earlier {
        Some(thread_spend_micros_on(&conn, tid)?.as_micros())
    } else {
        None
    };
    let history_rev = thread_history_rev_on(&conn, tid)?;
    let pending_steering = pending_steering_on(&conn, tid, None)?;
    let checkpoints = list_checkpoints_metadata_on(&conn, tid, DEFAULT_SNAPSHOT_CHECKPOINT_LIMIT)?;
    let draft = load_draft_on(&conn, tid)?.map(|d| d.text);
    let kv = load_thread_kv_extras_on(&conn, tid)?;
    let pinned_nodes = list_pinned_nodes_by_ids_on(&conn, tid, &kv.pinned_node_ids)?;
    let grounding_candidate_nodes = list_grounding_candidate_nodes_on(&conn, tid)?;
    let branch_head_owned: Option<String> = crate::query_opt(
        &conn,
        "SELECT active_head_node_id FROM threads WHERE id = ?1",
        [tid],
        |row| row.get::<_, Option<String>>(0),
    )?
    .flatten();
    let branch_head = branch_head_owned
        .as_deref()
        .or_else(|| nodes.last().map(|n| n.id.as_str()));
    let todos = list_todos_for_branch_on(&conn, tid, branch_head)?;
    let chat_file_nodes = list_nodes_with_files_on(&conn, tid, DEFAULT_SNAPSHOT_FILE_NODE_LIMIT)?;
    let background_tasks =
        list_background_tasks_on(&conn, Some(tid), DEFAULT_SNAPSHOT_BG_TASK_LIMIT)?;
    let thread_summary = if req.include_thread_summary {
        Some(list_thread_summary_on(&conn, tid)?)
    } else {
        None
    };
    let tree_outline = if req.include_tree_outline {
        Some(list_tree_outline_on(&conn, tid)?)
    } else {
        None
    };
    let search_hits = match req.search_query.as_deref().map(str::trim) {
        Some(q) if !q.is_empty() => Some(storage.search_nodes_filtered_on(
            &conn,
            q,
            Some(tid),
            DEFAULT_SNAPSHOT_SEARCH_LIMIT,
            &SearchNodesFilter::default(),
        )?),
        _ => None,
    };
    Ok(StorageThreadSnapshot {
        thread_id: req.thread_id.clone(),
        nodes,
        has_earlier_nodes: has_earlier,
        branch_folds,
        thread_spend_micros,
        history_rev,
        pending_steering,
        context_start_pin: kv.context_start_pin,
        checkpoints,
        draft,
        pinned_node_ids: kv.pinned_node_ids,
        pinned_nodes,
        reply_prefill: kv.reply_prefill,
        spend_limit_micros: kv.spend_limit_micros,
        excluded_json: kv.excluded_json,
        goal_json: kv.goal_json,
        persistent_override: kv.persistent_override,
        grounding_candidate_nodes,
        todos,
        chat_file_nodes,
        background_tasks,
        thread_summary,
        tree_outline,
        search_hits,
    })
}

impl StorageHandle {
    /// Loads a thread's active window, metadata, extras, and optional secondary panels in ONE
    /// pooled reader + ONE `BEGIN DEFERRED` snapshot.
    pub fn load_thread_snapshot(
        &self,
        req: &ThreadSnapshotRequest,
    ) -> BistreResult<StorageThreadSnapshot> {
        with_deferred_snapshot(self, "thread_snapshot", |conn| {
            load_thread_snapshot_on(self, conn, req)
        })
    }
}
