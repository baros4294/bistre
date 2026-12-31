//! Single-transaction thread snapshot loader (`load_thread_snapshot`) mirroring `load_boot_snapshot`.
//!
//! Reads the active node window, active head, draft, branch-fold presence, history revision,
//! batched KV extras, pending steering, checkpoints, grounding candidates, todos, file-bearing
//! nodes, and background tasks via one CTE + `UNION ALL` statement inside ONE `BEGIN DEFERRED`
//! snapshot, running conditional follow-ups only when required.

use std::collections::HashSet;

use bistre_protocol::{
    BackgroundTaskRecord, BistreResult, CheckpointMetadata, DagNode, NodeRecord, SearchHit,
    SearchNodesFilter, SteeringMessage, ThreadNodeSummary, ThreadSnapshotRequest, TodoItemRecord,
    TreeOutlineNode,
};

use crate::StorageHandle;
use crate::grounding_queries::load_grounding_candidates_from_hits_on;
use crate::node_lookup::{
    SnapshotConn, align_turn_boundary_on, load_active_branch_folds_on, with_deferred_snapshot,
};
use crate::thread_queries::{
    list_pinned_nodes_by_ids_on, list_thread_summary_on, list_tree_outline_on,
};
use crate::thread_snapshot_query::query_thread_snapshot_batched_on;
use crate::todo_repo::resolve_todos_for_branch_on;
use crate::wallet_repo::thread_spend_micros_on;

pub(crate) const DEFAULT_SNAPSHOT_CHECKPOINT_LIMIT: u32 = 50;
pub(crate) const DEFAULT_SNAPSHOT_BG_TASK_LIMIT: usize = 50;
pub(crate) const DEFAULT_SNAPSHOT_FILE_NODE_LIMIT: usize = 500;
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

pub(crate) fn apply_thread_kv_entry(key: &str, value: String, tid: &str, out: &mut ThreadKvExtras) {
    let Some(rest) = key.strip_suffix(tid) else {
        return;
    };
    match rest {
        "thread_context_start:" => out.context_start_pin = Some(value),
        "thread_pinned_nodes:" => out.pinned_node_ids = decode_pinned_ids(&value),
        "thread_spend_limit:" => {
            if let Ok(limit) = value.trim().parse::<i64>() {
                out.spend_limit_micros = Some(limit);
            }
        }
        "thread_reply_prefill:" => out.reply_prefill = Some(value),
        "thread_excluded:" => out.excluded_json = Some(value),
        "thread_goal:" => out.goal_json = Some(value),
        "thread_persistent:" => {
            out.persistent_override = parse_persistent_override(&value);
        }
        _ => {}
    }
}

pub(crate) fn load_thread_snapshot_on(
    storage: &StorageHandle,
    conn: SnapshotConn<'_>,
    req: &ThreadSnapshotRequest,
) -> BistreResult<StorageThreadSnapshot> {
    let tid = req.thread_id.as_str();
    let raw = query_thread_snapshot_batched_on(
        &conn,
        tid,
        req.node_window_limit,
        DEFAULT_SNAPSHOT_CHECKPOINT_LIMIT,
        DEFAULT_SNAPSHOT_FILE_NODE_LIMIT,
        DEFAULT_SNAPSHOT_BG_TASK_LIMIT,
    )?;
    let mut nodes = raw.nodes;
    let mut has_earlier = raw.has_earlier;
    if has_earlier {
        align_turn_boundary_on(&conn, tid, &mut nodes, &mut has_earlier)?;
    }
    let branch_folds = if raw.has_branch_folds {
        load_active_branch_folds_on(conn, tid, None, &nodes)?
    } else {
        Vec::new()
    };
    let thread_spend_micros = if has_earlier {
        Some(thread_spend_micros_on(&conn, tid)?.as_micros())
    } else {
        None
    };
    let kv = raw.kv;
    let pinned_nodes = if kv.pinned_node_ids.is_empty() {
        Vec::new()
    } else {
        list_pinned_nodes_by_ids_on(&conn, tid, &kv.pinned_node_ids)?
    };
    let grounding_candidate_nodes = if raw.grounding_hits.is_empty() {
        Vec::new()
    } else {
        load_grounding_candidates_from_hits_on(&conn, tid, &raw.grounding_hits)?
    };
    let branch_head = raw
        .active_head_node_id
        .as_deref()
        .or_else(|| nodes.last().map(|n| n.id.as_str()));
    let todos = resolve_todos_for_branch_on(&conn, tid, branch_head, raw.todos)?;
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
        history_rev: raw.history_rev,
        pending_steering: raw.pending_steering,
        context_start_pin: kv.context_start_pin,
        checkpoints: raw.checkpoints,
        draft: raw.draft,
        pinned_node_ids: kv.pinned_node_ids,
        pinned_nodes,
        reply_prefill: kv.reply_prefill,
        spend_limit_micros: kv.spend_limit_micros,
        excluded_json: kv.excluded_json,
        goal_json: kv.goal_json,
        persistent_override: kv.persistent_override,
        grounding_candidate_nodes,
        todos,
        chat_file_nodes: raw.chat_file_nodes,
        background_tasks: raw.background_tasks,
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
