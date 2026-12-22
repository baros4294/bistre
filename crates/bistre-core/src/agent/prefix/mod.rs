//! Immutable-prefix helpers for agent tool offers, mid-run saved memory deltas, and
//! `context_prune(fold)` head synchronization.

use std::collections::HashMap;

use bistre_protocol::{NodeRecord, ThreadMode, TrustPreset};
use bistre_storage::StorageHandle;
use serde_json::Value;

use crate::agent_tools::{ActiveToolCatalog, ToolPermission};

const MAX_SAVED_MEMORY_BYTES: usize = 4 * 1024;

/// Snapshots the saved memory entries currently eligible for `thread_id` at run start so
/// subsequent mid-run saves can be emitted as append-only trailing turn context instead of
/// mutating `frozen_system_prompt`.
pub(crate) fn snapshot_saved_memory_entries(
    storage: &StorageHandle,
    thread_id: &str,
) -> HashMap<String, (String, String)> {
    let mut out = HashMap::new();
    match storage.list_memory_entries(None) {
        Ok(entries) => {
            for e in entries
                .into_iter()
                .filter(|e| e.scope == "global" || e.scope_id == thread_id || e.pinned)
            {
                out.insert(e.id, (e.key, e.content.trim().to_owned()));
            }
        }
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "saved memory entries unavailable for baseline snapshot"
            );
        }
    }
    out
}

/// Formats saved memory entries created or updated after `baseline` as an append-only trailing
/// context section, keeping `frozen_system_prompt` byte-identical across turns.
pub(crate) fn saved_memory_delta_section(
    storage: &StorageHandle,
    thread_id: &str,
    baseline: &HashMap<String, (String, String)>,
) -> Option<String> {
    let entries = match storage.list_memory_entries(None) {
        Ok(entries) => entries,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                "saved memory entries unavailable for delta overlay"
            );
            return None;
        }
    };
    let mut delta = String::new();
    for e in entries
        .iter()
        .filter(|e| e.scope == "global" || e.scope_id == thread_id || e.pinned)
    {
        let trimmed = e.content.trim();
        let unchanged = baseline
            .get(&e.id)
            .is_some_and(|(k, c)| k == &e.key && c == trimmed);
        if !unchanged {
            delta.push_str("- ");
            delta.push_str(&e.key);
            delta.push_str(": ");
            delta.push_str(trimmed);
            delta.push('\n');
        }
    }
    if delta.is_empty() {
        None
    } else {
        Some(truncate_utf8(
            format!("[Saved memory update]\n{delta}"),
            MAX_SAVED_MEMORY_BYTES,
        ))
    }
}

fn truncate_utf8(mut text: String, max_bytes: usize) -> String {
    if text.len() <= max_bytes {
        return text;
    }
    let mut cut = max_bytes;
    while cut > 0 && !text.is_char_boundary(cut) {
        cut -= 1;
    }
    text.truncate(cut);
    text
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
    let mut notices = Vec::new();
    if catalog.trust_preset == TrustPreset::Off {
        return notices;
    }
    let mut probe = ActiveToolCatalog {
        canonical_schemas: catalog.canonical_schemas.clone(),
        permissions: catalog.permissions.clone(),
        trust_preset: catalog.trust_preset,
        read_only: catalog.read_only,
        ..ActiveToolCatalog::default()
    };
    let before = probe.canonical_schemas.len();
    crate::history_recall::offer(&mut probe, history);
    crate::goal::offer(&mut probe, storage, thread_id, mode);
    for schema in probe.canonical_schemas.get(before..).unwrap_or_default() {
        if let Some(name) = schema.get("name").and_then(Value::as_str) {
            notices.push(format!(
                "[Tool note] `{name}` is now relevant for this chat (manifest frozen for cache stability)."
            ));
        }
    }
    notices
}

/// Evaluates dynamic turn-tool offers (`task_control`, `context_prune`) without mutating
/// `catalog.canonical_schemas` when `catalog.manifest_frozen` is `true`.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit conditional turn-tool inputs with monotonic epoch freeze flags."
)]
pub(crate) fn offer_dynamic_turn_tools_impl(
    catalog: &mut ActiveToolCatalog,
    bg_tasks: &crate::bg_tasks::BackgroundTaskManager,
    thread_id: &str,
    mode: ThreadMode,
    estimated_tokens: u64,
    ctx_window: Option<u64>,
    task_control_offered: &mut bool,
    prune_offered: &mut bool,
) -> Vec<String> {
    let mut notices = Vec::new();
    if catalog.trust_preset == TrustPreset::Off {
        return notices;
    }
    let want_task_control = (*task_control_offered || bg_tasks.has_any_tasks(thread_id))
        && !catalog.read_only
        && catalog.permissions.get("task_control") != Some(&ToolPermission::Off);
    if want_task_control {
        let already = catalog
            .canonical_schemas
            .iter()
            .any(|s| s.get("name").and_then(Value::as_str) == Some("task_control"));
        if !already {
            if catalog.manifest_frozen {
                notices.push(
                    "[Tool note] Background tasks are active; `task_control` is relevant (manifest frozen for cache stability)."
                        .to_owned(),
                );
            } else {
                catalog
                    .canonical_schemas
                    .push(crate::tools::task_control_schema());
            }
        }
        *task_control_offered = true;
    }
    if catalog.manifest_frozen {
        let mut probe = ActiveToolCatalog {
            canonical_schemas: catalog.canonical_schemas.clone(),
            permissions: catalog.permissions.clone(),
            trust_preset: catalog.trust_preset,
            read_only: catalog.read_only,
            ..ActiveToolCatalog::default()
        };
        let before = probe.canonical_schemas.len();
        if crate::context_prune::offer(
            &mut probe,
            mode,
            estimated_tokens,
            ctx_window,
            *prune_offered,
        ) {
            *prune_offered = true;
            if probe.canonical_schemas.len() > before {
                notices.push(
                    "[Tool note] Context fill reached 30%; `context_prune` is relevant (manifest frozen for cache stability)."
                        .to_owned(),
                );
            }
        }
    } else if crate::context_prune::offer(
        catalog,
        mode,
        estimated_tokens,
        ctx_window,
        *prune_offered,
    ) {
        *prune_offered = true;
    }
    notices
}

/// Emits `ToolExecutionUpdated` for a completed tool call and refreshes `parent_id` if
/// `context_prune(action = "fold")` committed a `CompactionSummary` head.
#[expect(
    clippy::too_many_arguments,
    reason = "Forwards completed tool execution metadata to the event bus and fold-parent sync."
)]
pub(crate) fn emit_tool_done_and_sync_fold(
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
    sync_parent_after_fold(
        storage,
        thread_id,
        &call.name,
        parsed_args,
        out.ok,
        parent_id,
    );
}

/// Refreshes `parent_id` to the newly committed `CompactionSummary` head whenever `context_prune`
/// with `action == "fold"` succeeds so the subsequent tool-result node chains under the summary.
pub(crate) fn sync_parent_after_fold(
    storage: &StorageHandle,
    thread_id: &str,
    tool_name: &str,
    parsed_args: &Value,
    ok: bool,
    parent_id: &mut String,
) {
    if ok
        && tool_name == crate::context_prune::CONTEXT_PRUNE
        && parsed_args.get("action").and_then(Value::as_str) == Some("fold")
        && let Ok(Some(thread)) = storage.get_thread(thread_id)
        && let Some(new_head) = thread.active_head_node_id
        && new_head != *parent_id
    {
        *parent_id = new_head;
    }
}
