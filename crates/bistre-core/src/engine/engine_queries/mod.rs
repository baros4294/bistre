//! Lightweight backend query methods on [`InProcessEngine`]:
//! - Lazy workspace checkpoints (`list_checkpoints_metadata`, `get_checkpoint_blob`)
//! - Batched unread-done summary (`list_unread_done_summary`)
//! - Lightweight thread projections (`list_thread_summary`, `list_pinned_nodes`,
//!   `list_tree_outline`, `list_nodes_window_around`)
//!
//! Exposed on `InProcessEngine` without breaking existing `EngineClient` / IPC wire signatures.

mod boot;
mod turn_prep;

use std::collections::HashSet;
#[cfg(feature = "desktop-host")]
use std::sync::Arc;
use std::sync::atomic::Ordering;
use std::time::Instant;

use bistre_protocol::{
    BackgroundTaskRecord, BistreError, BistreResult, BootSnapshot, DiagnosticKey, NodeRecord,
    SearchHit, SearchNodesFilter,
};
use bistre_storage::StorageHandle;
pub use bistre_storage::{CheckpointMetadata, ThreadNodeSummary, TreeOutlineNode, UnreadDoneEntry};

pub use boot::register_allocator_reclaim_hook;
pub(crate) use boot::{
    BootHousekeepingGate, broadcast_cold_boot_batch, init_http_lock, reclaim_allocator_memory,
    reconcile_cold_boot_on_open,
};
pub(crate) use turn_prep::{PreparedTurn, find_assistant, load_thread_context};

use crate::engine::engine_impl::MAX_REPLY_GUIDANCE_CHARS;
use crate::off_worker::{blocking, off_worker};
use crate::tool_spill::{err_internal, err_invalid};
use crate::{BoxFuture, CORE_VERSION, InProcessEngine, diag_log};

/// Maximum accepted byte length for query entity identifiers.
const MAX_QUERY_ID_BYTES: usize = 256;

/// Validates a non-empty entity identifier for query methods.
/// Rejects empty/whitespace strings, leading/trailing whitespace, control characters, and oversize IDs.
pub(super) fn validate_query_id<'a>(raw: &'a str, field: &'static str) -> BistreResult<&'a str> {
    if raw.is_empty()
        || raw.len() > MAX_QUERY_ID_BYTES
        || raw.trim() != raw
        || raw.chars().any(char::is_control)
    {
        return Err(err_invalid(field));
    }
    Ok(raw)
}

/// Validates optional `SearchNodesFilter` fields before executing a filtered search query.
pub(super) fn validate_search_filter(filter: &SearchNodesFilter) -> BistreResult<()> {
    if let Some(ws) = filter.workspace_id.as_deref() {
        validate_query_id(ws, "workspace_id")?;
    }
    if let Some(after) = filter.created_after_ms
        && after < 0
    {
        return Err(err_invalid("created_after_ms"));
    }
    if let Some(before) = filter.created_before_ms
        && before < 0
    {
        return Err(err_invalid("created_before_ms"));
    }
    if let (Some(after), Some(before)) = (filter.created_after_ms, filter.created_before_ms)
        && after > before
    {
        return Err(err_invalid("search_date_range"));
    }
    Ok(())
}

/// Validates wallet ledger export parameters before dispatching to storage.
fn validate_wallet_export(since_unix_ms: i64, format: &str) -> BistreResult<()> {
    if since_unix_ms < 0 {
        return Err(err_invalid("since_unix_ms"));
    }
    if format.trim().is_empty() {
        return Err(err_invalid("wallet_ledger_export_format"));
    }
    Ok(())
}

/// Verifies projection invariants on a node window centered on `anchor_node_id`.
fn validate_window_projection(
    thread_id: &str,
    anchor_node_id: &str,
    nodes: &[NodeRecord],
) -> BistreResult<()> {
    let mut seen = HashSet::with_capacity(nodes.len());
    let mut has_anchor = false;
    for node in nodes {
        if node.thread_id != thread_id || !seen.insert(node.id.as_str()) {
            return Err(err_internal("window_projection_invariant"));
        }
        if node.id == anchor_node_id {
            has_anchor = true;
        }
    }
    if !has_anchor {
        return Err(err_internal("window_anchor_missing"));
    }
    Ok(())
}

/// Verifies projection invariants on a thread tree outline (unique IDs, no self-parent cycles).
fn validate_outline_projection(outline: &[TreeOutlineNode]) -> BistreResult<()> {
    let mut seen = HashSet::with_capacity(outline.len());
    for entry in outline {
        if !seen.insert(entry.id.as_str()) {
            return Err(err_internal("outline_duplicate_node"));
        }
        if entry.parent_id.as_deref() == Some(entry.id.as_str()) {
            return Err(err_internal("outline_self_parent"));
        }
    }
    Ok(())
}

impl InProcessEngine {
    async fn regenerate_reply_guided_inner(
        &self,
        thread_id: String,
        user_node_id: String,
        guidance: String,
        provider_id: Option<String>,
        model_id: Option<String>,
    ) -> BistreResult<String> {
        validate_query_id(&thread_id, "thread_id")?;
        validate_query_id(&user_node_id, "user_node_id")?;
        let guidance = guidance.trim().to_owned();
        if guidance.chars().count() > MAX_REPLY_GUIDANCE_CHARS {
            return Err(err_invalid("guidance_length"));
        }
        self.await_boot_housekeeping().await;
        let deps = self.execution_target_deps();
        let (tid, uid) = (thread_id.clone(), user_node_id.clone());
        let mut turn = blocking(move || {
            let turn =
                deps.prepare_thread_turn(&tid, (provider_id.as_deref(), model_id.as_deref()))?;
            if deps.storage.get_node(&tid, &uid)?.is_none() {
                return Err(BistreError::new(DiagnosticKey::StorageNotFound));
            }
            Ok(turn)
        })
        .await?;
        if !guidance.is_empty() {
            turn.system_prompt
                .push_str("\n\n[Direction for this reply]\n");
            turn.system_prompt.push_str(&guidance);
        }
        self.stop_previous_run(&thread_id).await?;
        self.spawn_prepared_stream_async(
            turn,
            user_node_id,
            crate::agent::RunApprovalPolicy::INTERACTIVE,
        )
        .await
    }

    async fn boot_snapshot_inner(&self, node_window_limit: usize) -> BistreResult<BootSnapshot> {
        let started = Instant::now();
        let mut snap = off_worker(&self.storage, move |s| {
            s.load_boot_snapshot(node_window_limit)
        })
        .await?;
        diag_log::record_slow_query("boot_snapshot", started.elapsed().as_millis());
        CORE_VERSION.clone_into(&mut snap.health.core_version);
        snap.health.active_runs = self.active_runs.load(Ordering::Relaxed);
        (snap.health.vault_state, snap.health.vault_detail) = self.vault_state_detail();
        if snap.providers.len() == 1 {
            if let Some(provider) = snap.providers.pop() {
                snap.providers.push(self.hydrate_provider(provider));
            }
        } else if !snap.providers.is_empty() {
            if self.is_vault_absent_unopened() {
                for provider in &mut snap.providers {
                    provider.has_api_key = false;
                    provider.key_hint.clear();
                }
            } else {
                let vault = self.vault();
                let mut key_buf = String::with_capacity(48);
                for provider in &mut snap.providers {
                    key_buf.clear();
                    key_buf.push_str("provider_api_key:");
                    key_buf.push_str(&provider.id);
                    let has_key = crate::events::ok_or_warn(
                        vault.contains(&key_buf),
                        "vault contains lookup failed",
                    )
                    .unwrap_or(false);
                    provider.has_api_key = has_key;
                    if !has_key {
                        provider.key_hint.clear();
                    }
                }
            }
        }
        Ok(snap)
    }

    crate::engine::engine_impl::async_methods! {
        self.regenerate_reply_guided(thread_id: String, user_node_id: String, guidance: String, provider_id: Option<String>, model_id: Option<String>) -> String => self.regenerate_reply_guided_inner(thread_id, user_node_id, guidance, provider_id, model_id).await;
        self.boot_snapshot(node_window_limit: usize) -> BootSnapshot => self.boot_snapshot_inner(node_window_limit).await;
        self.reclaim_idle_memory() -> () => {
            if let Some(local_stt) = self.local_stt.get() {
                local_stt.unload().await;
            }
            if let Some(pricing) = self.pricing.get() {
                pricing.evict_resident();
            }
            self.breakdown_cache.clear();
            self.exact_token_cache.clear();
            self.clear_opened_vault_cache();
            crate::raw_exchange::clear();
            off_worker(&self.storage, StorageHandle::reclaim_idle_memory).await?;
            reclaim_allocator_memory();
            Ok(())
        };
        self.list_checkpoints_metadata(thread_id: String, limit: u32) -> Vec<CheckpointMetadata> => {
            validate_query_id(&thread_id, "thread_id")?;
            if limit == 0 {
                return Ok(Vec::new());
            }
            off_worker(&self.storage, move |s| s.list_checkpoints_metadata(&thread_id, limit)).await
        };
        self.get_checkpoint_blob(checkpoint_id: String) -> Option<Vec<u8>> => {
            validate_query_id(&checkpoint_id, "checkpoint_id")?;
            off_worker(&self.storage, move |s| s.get_checkpoint_blob(&checkpoint_id)).await
        };
        self.list_unread_done_summary() -> Vec<UnreadDoneEntry> => off_worker(&self.storage, StorageHandle::list_unread_done_summary).await;
        self.list_thread_summary(thread_id: String) -> ThreadNodeSummary => {
            validate_query_id(&thread_id, "thread_id")?;
            off_worker(&self.storage, move |s| s.list_thread_summary(&thread_id)).await
        };
        self.list_pinned_nodes(thread_id: String) -> Vec<NodeRecord> => {
            validate_query_id(&thread_id, "thread_id")?;
            off_worker(&self.storage, move |s| s.list_pinned_nodes(&thread_id)).await
        };
        self.list_tree_outline(thread_id: String) -> Vec<TreeOutlineNode> => {
            validate_query_id(&thread_id, "thread_id")?;
            let outline = off_worker(&self.storage, move |s| s.list_tree_outline(&thread_id)).await?;
            validate_outline_projection(&outline)?;
            Ok(outline)
        };
        self.list_nodes_window_around(thread_id: String, anchor_node_id: String, before: u32, after: u32) -> Vec<NodeRecord> => {
            validate_query_id(&thread_id, "thread_id")?;
            validate_query_id(&anchor_node_id, "anchor_node_id")?;
            let (tid, aid) = (thread_id.clone(), anchor_node_id.clone());
            let nodes = off_worker(&self.storage, move |s| s.list_nodes_window_around(&tid, &aid, before, after)).await?;
            validate_window_projection(&thread_id, &anchor_node_id, &nodes)?;
            Ok(nodes)
        };
        self.get_background_task_output(task_id: String) -> Option<BackgroundTaskRecord> => {
            validate_query_id(&task_id, "task_id")?;
            #[cfg(feature = "desktop-host")]
            {
                let bg_tasks = Arc::clone(self.bg_tasks());
                blocking(move || bg_tasks.read_task_output(&task_id)).await
            }
            #[cfg(not(feature = "desktop-host"))]
            {
                off_worker(&self.storage, move |s| s.get_background_task(&task_id)).await
            }
        };
        self.export_wallet_ledger(since_unix_ms: i64, format: String) -> String => {
            validate_wallet_export(since_unix_ms, &format)?;
            off_worker(&self.storage, move |s| s.export_wallet_ledger(since_unix_ms, &format)).await
        };
        self.search_nodes_filtered(query: String, thread_id: Option<String>, limit: u32, filter: SearchNodesFilter) -> Vec<SearchHit> => {
            if let Some(tid) = thread_id.as_deref() {
                validate_query_id(tid, "thread_id")?;
            }
            validate_search_filter(&filter)?;
            if limit == 0 {
                return Ok(Vec::new());
            }
            off_worker(&self.storage, move |s| s.search_nodes_filtered(&query, thread_id.as_deref(), limit, &filter)).await
        };
    }
}

#[cfg(test)]
mod tests;
