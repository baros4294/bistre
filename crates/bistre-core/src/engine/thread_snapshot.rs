//! Single-RPC transactional thread snapshot (`load_thread_snapshot`) for `InProcessEngine`.
//!
//! Reads all thread data inside one `BEGIN DEFERRED` SQLite snapshot via `bistre_storage`, then
//! decodes grounding, chat files, goal, excluded nodes, and `RenderProjection` purely in memory.

use std::time::Instant;

use bistre_protocol::{
    BistreResult, RenderProjectionInput, RenderProjectionRequest, ThreadSnapshotRequest,
    project_thread_render_rows,
};

pub use bistre_protocol::ThreadSnapshot;

use crate::chat_files;
use crate::engine_grounding::aggregate_grounding_nodes_with_counter;
use crate::goal;
use crate::off_worker::off_worker;
use crate::platform::diag_log;
use crate::{BoxFuture, InProcessEngine};

fn build_thread_snapshot(
    storage: &bistre_storage::StorageHandle,
    req: &ThreadSnapshotRequest,
) -> BistreResult<ThreadSnapshot> {
    let raw = storage.load_thread_snapshot(req)?;
    let excluded_node_ids = crate::context_exclusion::decode(raw.excluded_json.as_deref())?;
    let goal = goal::decode(raw.goal_json.as_deref())?;
    let grounding = aggregate_grounding_nodes_with_counter(raw.grounding_candidate_nodes, || {});
    let chat_files = chat_files::from_nodes(raw.chat_file_nodes);
    #[expect(
        clippy::cast_possible_truncation,
        reason = "node_window_limit is clamped to u32::MAX before cast"
    )]
    let proj_limit = req.node_window_limit.min(u32::MAX as usize) as u32;
    let proj_req = RenderProjectionRequest {
        thread_id: raw.thread_id.clone(),
        selected_children: req.selected_children.clone(),
        show_thinking_cards: req.show_thinking_cards,
        show_tool_cards: req.show_tool_cards,
        is_streaming: req.is_streaming,
        streaming_text: None,
        streaming_thinking: None,
        before_node_id: None,
        from_node_id: None,
        limit: Some(proj_limit),
    };
    let proj_input = RenderProjectionInput {
        request: &proj_req,
        nodes: &raw.nodes,
        branch_folds: &raw.branch_folds,
        excluded_node_ids: &excluded_node_ids,
        pinned_context_node_id: raw.context_start_pin.as_deref(),
        pinned_reply_ids: &raw.pinned_node_ids,
        has_earlier: raw.has_earlier_nodes,
    };
    let render_projection = project_thread_render_rows(&proj_input);
    Ok(ThreadSnapshot {
        thread_id: raw.thread_id,
        nodes: raw.nodes,
        has_earlier_nodes: raw.has_earlier_nodes,
        thread_spend_micros: raw.thread_spend_micros,
        history_rev: raw.history_rev,
        pending_steering: raw.pending_steering,
        context_start_pin: raw.context_start_pin,
        checkpoints: raw.checkpoints,
        draft: raw.draft,
        pinned_node_ids: raw.pinned_node_ids,
        pinned_nodes: raw.pinned_nodes,
        reply_prefill: raw.reply_prefill.unwrap_or_default(),
        spend_limit_micros: raw.spend_limit_micros,
        excluded_node_ids,
        goal,
        persistent_override: raw.persistent_override,
        grounding,
        todos: raw.todos,
        chat_files,
        background_tasks: raw.background_tasks,
        render_projection,
        thread_summary: raw.thread_summary,
        tree_outline: raw.tree_outline,
        search_hits: raw.search_hits,
    })
}

impl InProcessEngine {
    crate::engine::engine_impl::async_methods! {
        self.load_thread_snapshot(request: ThreadSnapshotRequest) -> ThreadSnapshot => {
            let started = Instant::now();
            let snap = off_worker(&self.storage, move |s| build_thread_snapshot(s, &request)).await?;
            diag_log::record_slow_query("load_thread_snapshot", started.elapsed().as_millis());
            Ok(snap)
        };
    }
}
