//! Canonical flat `RenderRow` projection and lossless branch-unfold RPCs on `InProcessEngine`.

use std::collections::BTreeMap;

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, NodeId, NodePayload, RenderProjection,
    RenderProjectionInput, RenderProjectionRequest, UnfoldBranchRequest, UnfoldBranchResponse,
    dag::{project_dag_nodes_to_records, unfold_branch_until},
    project_thread_render_rows,
};

use crate::{BoxFuture, InProcessEngine};

/// Default bounded node window when callers omit `RenderProjectionRequest::limit`.
const DEFAULT_RENDER_PROJECTION_LIMIT: usize = 80;

/// Companion RPC table for [`EngineRenderClient`] methods dispatched over daemon IPC.
macro_rules! with_render_rpc_table {
    ($callback:ident) => {
        $callback! {
            Reply Idempotent Bin fn get_thread_render_projection(request: bistre_protocol::RenderProjectionRequest) -> bistre_protocol::RenderProjection;
            Reply Idempotent Bin fn unfold_branch(request: bistre_protocol::UnfoldBranchRequest) -> bistre_protocol::UnfoldBranchResponse;
        }
    };
}
pub(crate) use with_render_rpc_table;

macro_rules! render_trait_and_impl {
    ($($t:tt)*) => {
        crate::engine::engine_impl::companion_engine_trait!(EngineRenderClient; $($t)*);
    };
}
with_render_rpc_table!(render_trait_and_impl);

fn decode_pinned_reply_ids(raw: Option<&str>) -> Vec<String> {
    let Some(raw) = raw else {
        return Vec::new();
    };
    match serde_json::from_str::<Vec<String>>(raw) {
        Ok(ids) => ids,
        Err(err) => {
            tracing::warn!(error = %err, "malformed thread_pinned_nodes json ignored");
            Vec::new()
        }
    }
}

fn project_thread(
    storage: &bistre_storage::StorageHandle,
    request: &RenderProjectionRequest,
) -> BistreResult<RenderProjection> {
    let limit = request.limit.map_or(DEFAULT_RENDER_PROJECTION_LIMIT, |n| {
        usize::try_from(n).unwrap_or(usize::MAX)
    });
    let snap = storage.load_render_projection_snapshot(
        &request.thread_id,
        request.before_node_id.as_deref(),
        request.from_node_id.as_deref(),
        limit,
    )?;
    let excluded = crate::context_exclusion::decode(snap.excluded_json.as_deref())?;
    let pinned_replies = decode_pinned_reply_ids(snap.pinned_reply_ids_json.as_deref());
    let input = RenderProjectionInput {
        request,
        nodes: &snap.nodes,
        branch_folds: &snap.branch_folds,
        excluded_node_ids: &excluded,
        pinned_context_node_id: snap.pinned_context_node_id.as_deref(),
        pinned_reply_ids: &pinned_replies,
        has_earlier: snap.has_earlier,
    };
    Ok(project_thread_render_rows(&input))
}

fn validate_fold_node(
    dag: &bistre_protocol::InMemoryDag,
    raw_fold_id: &str,
    head_id: &NodeId,
) -> BistreResult<Option<NodeId>> {
    let fold_id = NodeId::parse(raw_fold_id).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_fold_node_id")
    })?;
    let fold_node = dag
        .get(&fold_id)
        .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
    match fold_node.payload.as_ref() {
        NodePayload::BranchFold {
            folded_branch_head, ..
        } if folded_branch_head == head_id => {
            Ok(fold_node.parents.first().filter(|p| *p != head_id).copied())
        }
        _ => Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "fold_node_mismatch",
        )),
    }
}

fn unfold_thread_branch(
    storage: &bistre_storage::StorageHandle,
    request: &UnfoldBranchRequest,
) -> BistreResult<UnfoldBranchResponse> {
    if request.thread_id.trim().is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "empty_thread_id",
        ));
    }
    let head_id = NodeId::parse(&request.folded_branch_head).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "invalid_folded_branch_head")
    })?;
    let dag = storage.load_thread_dag(&request.thread_id)?;
    let stop_at = request
        .fold_node_id
        .as_deref()
        .map(|raw_fold_id| validate_fold_node(&dag, raw_fold_id, &head_id))
        .transpose()?
        .flatten();
    let unfolded = unfold_branch_until(&dag, &head_id, stop_at.as_ref())?;
    let nodes = project_dag_nodes_to_records(&unfolded);
    let excluded = crate::context_exclusion::load(storage, &request.thread_id)?;
    let pinned_context =
        storage.get_kv_meta(&format!("thread_context_start:{}", request.thread_id))?;
    let pinned_raw = storage.get_kv_meta(&format!("thread_pinned_nodes:{}", request.thread_id))?;
    let pinned_replies = decode_pinned_reply_ids(pinned_raw.as_deref());
    let proj_req = RenderProjectionRequest {
        thread_id: request.thread_id.clone(),
        selected_children: BTreeMap::new(),
        show_thinking_cards: request.show_thinking_cards,
        show_tool_cards: request.show_tool_cards,
        is_streaming: false,
        streaming_text: None,
        streaming_thinking: None,
        before_node_id: None,
        from_node_id: None,
        limit: None,
    };
    let input = RenderProjectionInput {
        request: &proj_req,
        nodes: &nodes,
        branch_folds: &[],
        excluded_node_ids: &excluded,
        pinned_context_node_id: pinned_context.as_deref(),
        pinned_reply_ids: &pinned_replies,
        has_earlier: false,
    };
    let proj = project_thread_render_rows(&input);
    Ok(UnfoldBranchResponse {
        thread_id: request.thread_id.clone(),
        folded_branch_head: request.folded_branch_head.clone(),
        fold_node_id: request.fold_node_id.clone(),
        nodes,
        rows: proj.rows,
    })
}

impl InProcessEngine {
    crate::engine::engine_impl::async_methods! {
        self.get_thread_render_projection(request: RenderProjectionRequest) -> RenderProjection => crate::off_worker::off_worker(&self.storage, move |s| {
            project_thread(s, &request)
        }).await;
        self.unfold_branch(request: UnfoldBranchRequest) -> UnfoldBranchResponse => crate::off_worker::off_worker(&self.storage, move |s| {
            unfold_thread_branch(s, &request)
        }).await;
    }
}
