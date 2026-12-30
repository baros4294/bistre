//! Unified fail-closed tool-call execution pipeline for parent and subagent turns.

mod authorize;
mod parent;
mod parent_commit;
mod pipeline;
mod subagent;

use std::sync::Arc;

use crate::providers::AtomicStopSignal;

use bistre_storage::StorageHandle;
use serde_json::Value;
use tokio::sync::broadcast;

use crate::agent::RunApprovalPolicy;
use crate::agent::spawn_subagent::HelperContext;
#[cfg(feature = "desktop-host")]
use crate::agent::tool_prefetch::prefetch_parallel_reads;
use crate::agent_tools::ActiveToolCatalog;
use crate::engine_runs::StreamServices;
use crate::replay_policy::StoredToolCall;
use crate::tool_spill::spill_off_worker;

pub(crate) use crate::turn_context::format_turn_meter;

use self::parent::ParentBatchAdapter;
use self::pipeline::run_tool_batch;
use self::subagent::SubagentBatchAdapter;

/// Outcome of executing all tool calls emitted in one assistant turn.
#[expect(
    clippy::struct_excessive_bools,
    reason = "Independent batch results the run loop reads one by one."
)]
#[derive(Debug)]
pub(crate) struct ToolBatchOutcome {
    pub last_node_id: String,
    pub any_succeeded: bool,
    pub all_failed: bool,
    pub cancelled: bool,
    /// `ask_user` ran: the run ends here and the user's next message is the answer.
    pub waiting_for_user: bool,
    /// A `steer` lane message arrived at a tool boundary; remaining unstarted tools were skipped.
    pub steered: bool,
}

/// Structured per-call result collected during an ephemeral subagent step.
#[derive(Debug, Clone, PartialEq, Eq)]
pub(crate) struct SubagentToolCallOutcome {
    pub call_id: String,
    pub tool_name: String,
    pub output_text: String,
    pub is_error: bool,
}

/// Outcome of executing all tool calls emitted in one ephemeral subagent step.
#[derive(Debug)]
pub(crate) struct SubagentToolBatchOutcome {
    pub outcomes: Vec<SubagentToolCallOutcome>,
    pub cancelled: bool,
}

/// Shared immutable handles for executing one tool batch across parent or subagent mode.
pub(super) struct BatchContext<'a, 'b> {
    pub storage: &'a Arc<StorageHandle>,
    pub services: &'a StreamServices,
    pub events_tx: &'a broadcast::Sender<crate::BroadcastEvent>,
    pub cancel_flag: &'a Arc<AtomicStopSignal>,
    pub catalog: &'a ActiveToolCatalog,
    pub thread_id: &'a str,
    pub run_id: &'a str,
    pub helper: &'a HelperContext<'a, 'b>,
    pub run_policy: &'a RunApprovalPolicy,
}

/// Formats a single-line human-readable running summary from a tool name and its primary argument.
pub(crate) fn format_tool_summary(name: &str, raw: &str) -> String {
    let trimmed = raw.trim();
    if trimmed.is_empty() {
        return format!("Running {name}");
    }
    let flat: String = trimmed.split_whitespace().collect::<Vec<_>>().join(" ");
    let preview = if flat.chars().count() > 120 {
        format!("{}...", flat.chars().take(117).collect::<String>())
    } else {
        flat
    };
    format!("{name} {preview}")
}

/// Builds a single-line human-readable running summary from a tool name and parsed arguments.
pub(crate) fn running_tool_summary(name: &str, args: &Value) -> String {
    for key in ["path", "from", "pattern", "command", "url", "query"] {
        if let Some(raw) = args.get(key).and_then(Value::as_str) {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            if name == "read" && key == "path" {
                let summary = format_tool_summary(name, trimmed);
                let start = args.get("start_line").and_then(Value::as_u64);
                let end = args.get("end_line").and_then(Value::as_u64);
                return match (start, end) {
                    (Some(s), Some(e)) => format!("{summary} L{s}-{e}"),
                    (Some(s), None) => format!("{summary} L{s}+"),
                    _ => summary,
                };
            }
            return format_tool_summary(name, trimmed);
        }
    }
    format!("Running {name}")
}

/// Enforces truncate-before-wrap untrusted framing at the tool batch boundary before spilling
/// oversized output to disk or persisting to `NodeRole::Tool`.
pub(crate) async fn finalize_tool_output(
    data_dir: &std::path::Path,
    thread_id: &str,
    call_id: &str,
    out: &mut crate::tools::ToolExecutionOutput,
) -> String {
    out.ensure_framed();
    spill_off_worker(data_dir, thread_id, call_id, &out.output_text).await
}

/// Executes every tool call emitted by an ephemeral subagent step through the shared parent
/// policy, approval, hook, and dispatch pipeline without writing parent conversation nodes.
#[expect(
    clippy::too_many_arguments,
    reason = "Stable crate-internal entrypoint preserving subagent call-site ergonomics."
)]
pub(crate) async fn execute_subagent_tool_batch(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    cancel_flag: &Arc<AtomicStopSignal>,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    calls: &[StoredToolCall],
    helper: &HelperContext<'_, '_>,
    run_policy: &RunApprovalPolicy,
    allowed_tools: &[String],
) -> SubagentToolBatchOutcome {
    let ctx = BatchContext {
        storage,
        services,
        events_tx,
        cancel_flag,
        catalog,
        thread_id,
        run_id,
        helper,
        run_policy,
    };
    let mut adapter = SubagentBatchAdapter::new(cancel_flag, allowed_tools, calls.len());
    run_tool_batch(&ctx, calls, &mut adapter).await;
    adapter.into_outcome()
}

/// Executes every tool call emitted by an assistant turn, enforcing `TrustPreset`,
/// `ToolApprovalBroker` permits, `ReadLedger`, lifecycle hooks, output spilling, and guaranteed
/// `NodeRole::Tool` pairing (even on denial, cancellation, or error).
#[cfg(test)]
#[expect(
    clippy::too_many_arguments,
    reason = "Stable crate-internal entrypoint preserving engine run loop call-site ergonomics."
)]
pub(crate) async fn execute_tool_batch(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    cancel_flag: &Arc<AtomicStopSignal>,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    assistant_node_id: &str,
    run_step_seq: &mut u32,
    calls: &[StoredToolCall],
    helper: &HelperContext<'_, '_>,
    run_policy: &RunApprovalPolicy,
    meter_footer: Option<&str>,
) -> ToolBatchOutcome {
    execute_tool_batch_from_parent(
        storage,
        services,
        events_tx,
        cancel_flag,
        catalog,
        thread_id,
        run_id,
        (assistant_node_id, assistant_node_id),
        run_step_seq,
        calls,
        helper,
        run_policy,
        meter_footer,
    )
    .await
}

#[expect(
    clippy::too_many_arguments,
    reason = "Orchestrates tool execution batch with explicit initial parent node for resumed batches."
)]
pub(crate) async fn execute_tool_batch_from_parent(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<crate::BroadcastEvent>,
    cancel_flag: &Arc<AtomicStopSignal>,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    (assistant_node_id, initial_parent_id): (&str, &str),
    run_step_seq: &mut u32,
    calls: &[StoredToolCall],
    helper: &HelperContext<'_, '_>,
    run_policy: &RunApprovalPolicy,
    meter_footer: Option<&str>,
) -> ToolBatchOutcome {
    #[cfg(feature = "desktop-host")]
    let prefetched = prefetch_parallel_reads(
        storage,
        services,
        catalog,
        cancel_flag,
        thread_id,
        run_id,
        *run_step_seq,
        run_policy,
        calls,
    )
    .await;
    if let Some(meter) = meter_footer.filter(|m| !m.is_empty()) {
        crate::diag_log::record("debug", "turn_meter", meter);
    }

    let ctx = BatchContext {
        storage,
        services,
        events_tx,
        cancel_flag,
        catalog,
        thread_id,
        run_id,
        helper,
        run_policy,
    };
    let mut adapter = ParentBatchAdapter::new(
        &ctx,
        assistant_node_id,
        initial_parent_id,
        run_step_seq,
        #[cfg(feature = "desktop-host")]
        prefetched,
    );
    run_tool_batch(&ctx, calls, &mut adapter).await;
    adapter.into_outcome(calls.is_empty())
}

#[cfg(test)]
#[path = "../tool_batch_commit_tests.rs"]
mod commit_tests;
