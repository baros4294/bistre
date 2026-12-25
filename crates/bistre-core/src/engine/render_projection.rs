//! Canonical flat `RenderRow` projection RPC on `InProcessEngine`.

use bistre_protocol::{
    BistreResult, NodeKind, RenderProjection, RenderProjectionInput, RenderProjectionRequest,
    project_thread_render_rows,
};

use crate::{BoxFuture, InProcessEngine};

/// Companion RPC table for [`EngineRenderClient`] methods dispatched over daemon IPC.
macro_rules! with_render_rpc_table {
    ($callback:ident) => {
        $callback! {
            Reply Idempotent fn get_thread_render_projection(request: bistre_protocol::RenderProjectionRequest) -> bistre_protocol::RenderProjection;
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

fn load_pinned_reply_ids(
    storage: &bistre_storage::StorageHandle,
    thread_id: &str,
) -> BistreResult<Vec<String>> {
    let key = format!("thread_pinned_nodes:{thread_id}");
    let Some(raw) = storage.get_kv_meta(&key)? else {
        return Ok(Vec::new());
    };
    match serde_json::from_str::<Vec<String>>(&raw) {
        Ok(ids) => Ok(ids),
        Err(_) => Ok(Vec::new()),
    }
}

fn project_thread(
    storage: &bistre_storage::StorageHandle,
    request: &RenderProjectionRequest,
) -> BistreResult<RenderProjection> {
    let nodes = storage.list_nodes(&request.thread_id)?;
    let branch_folds = storage.list_dag_nodes(&request.thread_id, Some(NodeKind::BranchFold))?;
    let excluded = crate::context_exclusion::load(storage, &request.thread_id)?;
    let pinned_context =
        storage.get_kv_meta(&format!("thread_context_start:{}", request.thread_id))?;
    let pinned_replies = load_pinned_reply_ids(storage, &request.thread_id)?;
    let input = RenderProjectionInput {
        request,
        nodes: &nodes,
        branch_folds: &branch_folds,
        excluded_node_ids: &excluded,
        pinned_context_node_id: pinned_context.as_deref(),
        pinned_reply_ids: &pinned_replies,
    };
    Ok(project_thread_render_rows(&input))
}

impl InProcessEngine {
    crate::engine::engine_impl::async_methods! {
        self.get_thread_render_projection(request: RenderProjectionRequest) -> RenderProjection => crate::off_worker::off_worker(&self.storage, move |s| {
            project_thread(s, &request)
        }).await;
    }
}
