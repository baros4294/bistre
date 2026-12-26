//! Canonical flat `RenderRow` projection RPC on `InProcessEngine`.

use bistre_protocol::{
    BistreResult, RenderProjection, RenderProjectionInput, RenderProjectionRequest,
    project_thread_render_rows,
};

use crate::{BoxFuture, InProcessEngine};

/// Default bounded node window when callers omit `RenderProjectionRequest::limit`.
const DEFAULT_RENDER_PROJECTION_LIMIT: usize = 80;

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

impl InProcessEngine {
    crate::engine::engine_impl::async_methods! {
        self.get_thread_render_projection(request: RenderProjectionRequest) -> RenderProjection => crate::off_worker::off_worker(&self.storage, move |s| {
            project_thread(s, &request)
        }).await;
    }
}
