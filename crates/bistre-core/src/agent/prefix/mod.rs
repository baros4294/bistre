//! Immutable-prefix helpers for agent tool offers, mid-run saved memory deltas, and
//! `context_prune(fold)` head synchronization.

use std::collections::HashMap;

use bistre_protocol::{NodeRecord, ThreadMode, TrustPreset};
use bistre_storage::{MemoryAccessScope, StorageHandle};
use serde_json::Value;

use crate::agent_tools::ActiveToolCatalog;
#[cfg(feature = "desktop-host")]
use crate::agent_tools::ToolPermission;

const MAX_SAVED_MEMORY_BYTES: usize = 4 * 1024;

fn eligible_memory_entries(
    storage: &StorageHandle,
    thread_id: &str,
) -> Vec<(String, String, String)> {
    let project_id = crate::agent_context::resolve_thread_project(storage, thread_id);
    let workspace_id = crate::agent_context::resolve_thread_workspace(storage, thread_id);
    let access = MemoryAccessScope::new(thread_id, project_id.as_deref())
        .with_workspace(workspace_id.as_deref());
    match storage.list_memory_entries_scoped(None, &access) {
        Ok(entries) => entries
            .into_iter()
            .map(|e| (e.id, e.key, e.content.trim().to_owned()))
            .collect(),
        Err(err) => {
            tracing::warn!(key = err.key.as_key(), "saved memory entries unavailable");
            Vec::new()
        }
    }
}

fn probe_catalog(catalog: &ActiveToolCatalog) -> ActiveToolCatalog {
    ActiveToolCatalog {
        canonical_schemas: catalog.canonical_schemas.clone(),
        permissions: catalog.permissions.clone(),
        trust_preset: catalog.trust_preset,
        read_only: catalog.read_only,
        ..ActiveToolCatalog::default()
    }
}

/// Snapshots saved memory entries eligible for `thread_id` at run start.
pub(crate) fn snapshot_saved_memory_entries(
    storage: &StorageHandle,
    thread_id: &str,
) -> HashMap<String, (String, String)> {
    eligible_memory_entries(storage, thread_id)
        .into_iter()
        .map(|(id, k, c)| (id, (k, c)))
        .collect()
}

/// Formats saved memory entries created or updated after `baseline` as an append-only trailing
/// context section, keeping `frozen_system_prompt` byte-identical across turns.
pub(crate) fn saved_memory_delta_section(
    storage: &StorageHandle,
    thread_id: &str,
    baseline: &HashMap<String, (String, String)>,
) -> Option<String> {
    let mut delta = String::new();
    for (id, key, content) in eligible_memory_entries(storage, thread_id) {
        if baseline
            .get(&id)
            .is_none_or(|(k, c)| k != &key || c != &content)
        {
            delta.push_str("- ");
            delta.push_str(&key);
            delta.push_str(": ");
            delta.push_str(&content);
            delta.push('\n');
        }
    }
    if delta.is_empty() {
        return None;
    }
    let mut text = format!("[Saved memory update]\n{delta}");
    if text.len() > MAX_SAVED_MEMORY_BYTES {
        text.truncate(text.floor_char_boundary(MAX_SAVED_MEMORY_BYTES));
    }
    Some(crate::tools::untrusted::wrap_untrusted(
        "saved_memory_update",
        &text,
    ))
}

/// Evaluates turn-scoped tool offers against a frozen manifest without mutating
/// `catalog.canonical_schemas`, returning trailing availability notices instead.
pub(crate) fn offer_turn_tools_frozen(
    catalog: &ActiveToolCatalog,
    storage: &StorageHandle,
    thread_id: &str,
    mode: ThreadMode,
    history: &[NodeRecord],
) -> Vec<String> {
    if catalog.trust_preset == TrustPreset::Off {
        return Vec::new();
    }
    let mut probe = probe_catalog(catalog);
    let before = probe.canonical_schemas.len();
    crate::history_recall::offer(&mut probe, history);
    crate::goal::offer(&mut probe, storage, thread_id, mode);
    probe.canonical_schemas.get(before..).unwrap_or_default().iter()
        .filter_map(|s| s.get("name").and_then(Value::as_str))
        .map(|name| format!("[Tool note] `{name}` is now relevant for this chat (manifest frozen for cache stability)."))
        .collect()
}

/// Evaluates dynamic turn-tool offers (`task_control`, `context_prune`) without mutating
/// `catalog.canonical_schemas` when `catalog.manifest_frozen` is `true`.
#[expect(
    clippy::too_many_arguments,
    reason = "Conditional turn-tool inputs with monotonic epoch freeze flags."
)]
pub(crate) fn offer_dynamic_turn_tools_impl(
    catalog: &mut ActiveToolCatalog,
    #[cfg(feature = "desktop-host")] bg_tasks: &crate::bg_tasks::BackgroundTaskManager,
    #[cfg(feature = "desktop-host")] thread_id: &str,
    #[cfg(not(feature = "desktop-host"))] _thread_id: &str,
    mode: ThreadMode,
    estimated_tokens: u64,
    ctx_window: Option<u64>,
    #[cfg(feature = "desktop-host")] task_control_offered: &mut bool,
    #[cfg(not(feature = "desktop-host"))] _task_control_offered: &mut bool,
    prune_offered: &mut bool,
) -> Vec<String> {
    let mut notices = Vec::new();
    if catalog.trust_preset == TrustPreset::Off {
        return notices;
    }
    #[cfg(feature = "desktop-host")]
    {
        let want_tc = (*task_control_offered || bg_tasks.has_any_tasks(thread_id))
            && !catalog.read_only
            && catalog.permissions.get("task_control") != Some(&ToolPermission::Off);
        if want_tc {
            let has_tc = catalog
                .canonical_schemas
                .iter()
                .any(|s| s.get("name").and_then(Value::as_str) == Some("task_control"));
            if !has_tc {
                if catalog.manifest_frozen {
                    notices.push("[Tool note] Background tasks are active; `task_control` is relevant (manifest frozen for cache stability).".to_owned());
                } else {
                    catalog
                        .canonical_schemas
                        .push(crate::tools::task_control_schema());
                }
            }
            *task_control_offered = true;
        }
    }
    let frozen = catalog.manifest_frozen;
    let mut probe;
    let target = if frozen {
        probe = probe_catalog(catalog);
        &mut probe
    } else {
        catalog
    };
    let before = target.canonical_schemas.len();
    if crate::context_prune::offer(target, mode, estimated_tokens, ctx_window, *prune_offered) {
        *prune_offered = true;
        if frozen && target.canonical_schemas.len() > before {
            notices.push("[Tool note] Context fill reached 30%; `context_prune` is relevant (manifest frozen for cache stability).".to_owned());
        }
    }
    notices
}

/// Emits `ToolExecutionUpdated` for a completed tool call and refreshes `parent_id` if
/// `context_prune(action = "fold")` committed a `CompactionSummary` head.
#[expect(
    clippy::too_many_arguments,
    reason = "Forwards completed tool execution metadata to the event bus and fold-parent sync."
)]
pub(crate) fn emit_tool_done_sync_fold(
    storage: &StorageHandle,
    events_tx: &tokio::sync::broadcast::Sender<crate::EngineEvent>,
    thread_id: &str,
    run_id: &str,
    call: &crate::replay_policy::StoredToolCall,
    parsed_args: &Value,
    out: &crate::tools::ToolExecutionOutput,
    step_status: &str,
    spilled: String,
    duration_ms: i64,
    parent_id: &mut String,
) {
    crate::events::emit(
        events_tx,
        crate::EngineEvent::ToolExecutionUpdated {
            thread_id: thread_id.to_owned(),
            run_id: run_id.to_owned(),
            call_id: call.call_id.clone(),
            tool_name: call.name.clone(),
            arguments_json: call.arguments_json.clone(),
            risk_tier: out.risk_tier,
            status: step_status.to_owned(),
            summary: out.summary.clone(),
            output_text: spilled,
            diff_text: out.diff_text.clone(),
            checkpoint_id: out.checkpoint_id.clone(),
            duration_ms,
        },
    );
    if out.ok
        && call.name == crate::context_prune::CONTEXT_PRUNE
        && parsed_args.get("action").and_then(Value::as_str) == Some("fold")
        && let Ok(Some(thread)) = storage.get_thread(thread_id)
        && let Some(new_head) = thread.active_head_node_id
        && new_head != *parent_id
    {
        *parent_id = new_head;
    }
}
