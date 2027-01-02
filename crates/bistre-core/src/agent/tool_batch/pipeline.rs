//! Shared staged tool-call execution pipeline parameterized by a thin mode/sink adapter.

use std::future::Future;
#[cfg(feature = "desktop-host")]
use std::path::PathBuf;
use std::pin::Pin;

use bistre_protocol::{BistreError, BistreResult, CapabilityToken, ToolRiskTier};
use serde_json::Value;

use crate::agent::shell_prefix_allowlist::append_approval_feedback;
use crate::agent_tools::{dispatch_with_progress, parse_tool_arguments};
#[cfg(feature = "desktop-host")]
use crate::agent_tools::{pre_tool_hook_verdict, run_post_tool_hooks};
use crate::replay_policy::StoredToolCall;
use crate::tool_spill::err_stream;
use crate::tools::{ToolExecutionOutput, classify_tool_risk};

use super::authorize::{ToolAuthOutcome, authorize_tool_call};
use super::{BatchContext, finalize_tool_output};

/// Gate returned by [`BatchAdapter::before_parse`].
pub(super) enum CallGate {
    Proceed,
    Skip,
}

/// Gate returned by [`BatchAdapter::before_authorize`].
pub(super) enum AuthorizePrep {
    Proceed { skip_approval_for_prefetch: bool },
    Skip,
}

/// Result of preparing tool dispatch in [`BatchAdapter::prepare_dispatch`].
pub(super) enum DispatchPrep {
    /// Reuse a pre-executed read-only prefetch outcome without running dispatch again.
    #[cfg(feature = "desktop-host")]
    Prefetched(BistreResult<ToolExecutionOutput>),
    /// Execute live dispatch with an optional parent assistant node ID.
    RunLive { assistant_node_id: Option<String> },
    /// Pre-dispatch durability journal failed; the adapter already recorded the rejection.
    Abort,
}

/// Terminal outcome of one tool call flowing through the shared pipeline.
pub(super) enum CallOutcome<'a> {
    InvalidArgs,
    AuthRejected {
        risk: ToolRiskTier,
        message: String,
        cancelled: bool,
    },
    #[cfg(feature = "desktop-host")]
    HookBlocked {
        risk: ToolRiskTier,
        message: String,
        cancelled: bool,
    },
    Succeeded {
        parsed_args: Value,
        out: Box<ToolExecutionOutput>,
        spilled: String,
        committed_text: String,
        cancelled: bool,
    },
    Failed {
        tool_name: &'a str,
        risk: ToolRiskTier,
        err: BistreError,
        approval_feedback: Option<String>,
        cancelled: bool,
    },
}

/// Mode/sink adapter decoupling shared per-call pipeline stages from parent durability/events
/// and subagent ephemeral output collection. Async hooks return type-erased futures to preserve
/// `dyn BatchAdapter` dispatch without generic monomorphization growth.
pub(super) trait BatchAdapter: Send {
    fn prepare_segment<'a>(
        &'a mut self,
        _call_idx: usize,
        _calls: &'a [StoredToolCall],
    ) -> crate::BoxFuture<'a, ()> {
        Box::pin(std::future::ready(()))
    }

    fn before_parse(&mut self, call_idx: usize, call: &StoredToolCall) -> CallGate;

    fn before_authorize<'a>(
        &'a mut self,
        _call_idx: usize,
        _call: &'a StoredToolCall,
        _risk: ToolRiskTier,
    ) -> crate::BoxFuture<'a, AuthorizePrep> {
        Box::pin(std::future::ready(AuthorizePrep::Proceed {
            skip_approval_for_prefetch: false,
        }))
    }

    fn on_starting(&mut self, _call: &StoredToolCall, _parsed_args: &Value, _risk: ToolRiskTier) {}

    fn prepare_dispatch<'a>(
        &'a mut self,
        _call: &'a StoredToolCall,
        _risk: ToolRiskTier,
    ) -> crate::BoxFuture<'a, DispatchPrep> {
        Box::pin(std::future::ready(DispatchPrep::RunLive {
            assistant_node_id: None,
        }))
    }

    fn record_outcome<'a>(
        &'a mut self,
        call: &'a StoredToolCall,
        outcome: CallOutcome<'a>,
    ) -> crate::BoxFuture<'a, ()>;
}

/// Executes every call in a batch through the unified staged pipeline:
/// parse args -> classify risk -> authorize & monotonic refresh -> pre-tool hooks ->
/// cancellable dispatch -> truncate-before-wrap framing & spill -> post-tool hooks -> settle.
#[inline(never)]
pub(super) fn run_tool_batch<'a>(
    ctx: &'a BatchContext<'_, '_>,
    calls: &'a [StoredToolCall],
    adapter: &'a mut (dyn BatchAdapter + 'a),
) -> Pin<Box<dyn Future<Output = ()> + Send + 'a>> {
    Box::pin(async move {
        for call_idx in 0..calls.len() {
            run_single_call(ctx, calls, call_idx, adapter).await;
        }
    })
}

async fn run_single_call(
    ctx: &BatchContext<'_, '_>,
    calls: &[StoredToolCall],
    call_idx: usize,
    adapter: &mut dyn BatchAdapter,
) {
    adapter.prepare_segment(call_idx, calls).await;
    let Some(call) = calls.get(call_idx) else {
        return;
    };
    if matches!(adapter.before_parse(call_idx, call), CallGate::Skip) {
        return;
    }
    let Some(parsed_args) = parse_tool_arguments(&call.arguments_json) else {
        adapter.record_outcome(call, CallOutcome::InvalidArgs).await;
        return;
    };
    let risk = classify_call_risk(&call.name, &parsed_args);
    let skip_approval = match adapter.before_authorize(call_idx, call, risk).await {
        AuthorizePrep::Proceed {
            skip_approval_for_prefetch,
        } => skip_approval_for_prefetch,
        AuthorizePrep::Skip => return,
    };

    let (tool_name, approval_feedback, refreshed_token, mut call_cancelled) =
        match authorize_tool_call(ctx, call, &parsed_args, risk, skip_approval).await {
            ToolAuthOutcome::Authorized {
                tool_name,
                approval_feedback,
                refreshed_token,
                cancelled,
            } => (tool_name, approval_feedback, refreshed_token, cancelled),
            ToolAuthOutcome::Rejected { message, cancelled } => {
                adapter
                    .record_outcome(
                        call,
                        CallOutcome::AuthRejected {
                            risk,
                            message,
                            cancelled,
                        },
                    )
                    .await;
                return;
            }
        };

    adapter.on_starting(call, &parsed_args, risk);
    #[cfg(feature = "desktop-host")]
    let hook_roots = {
        let (hook_roots, hook_blocked, hook_cancelled) =
            run_pre_tool_hooks(ctx, &call.name, tool_name, &parsed_args).await;
        call_cancelled |= hook_cancelled;
        if let Some(message) = hook_blocked {
            adapter
                .record_outcome(
                    call,
                    CallOutcome::HookBlocked {
                        risk,
                        message,
                        cancelled: call_cancelled,
                    },
                )
                .await;
            return;
        }
        hook_roots
    };

    let (exec_res, dispatch_cancelled) = match adapter.prepare_dispatch(call, risk).await {
        #[cfg(feature = "desktop-host")]
        DispatchPrep::Prefetched(outcome) => (outcome, false),
        DispatchPrep::RunLive { assistant_node_id } => {
            dispatch_cancellable(
                ctx,
                refreshed_token,
                assistant_node_id.as_deref(),
                call,
                risk,
                &parsed_args,
            )
            .await
        }
        DispatchPrep::Abort => return,
    };
    call_cancelled |= dispatch_cancelled;

    match exec_res {
        Ok(mut out) => {
            let spilled = finalize_tool_output(
                &ctx.services.data_dir,
                ctx.thread_id,
                &call.call_id,
                &mut out,
            )
            .await;
            let committed_text =
                append_approval_feedback(spilled.clone(), approval_feedback.as_deref());
            #[cfg(feature = "desktop-host")]
            for ws in &hook_roots {
                run_post_tool_hooks(ctx.storage, ws, tool_name, ctx.cancel_flag).await;
            }
            adapter
                .record_outcome(
                    call,
                    CallOutcome::Succeeded {
                        parsed_args,
                        out: Box::new(out),
                        spilled,
                        committed_text,
                        cancelled: call_cancelled,
                    },
                )
                .await;
        }
        Err(err) => {
            adapter
                .record_outcome(
                    call,
                    CallOutcome::Failed {
                        tool_name,
                        risk,
                        err,
                        approval_feedback,
                        cancelled: call_cancelled,
                    },
                )
                .await;
        }
    }
}

fn classify_call_risk(name: &str, parsed_args: &Value) -> ToolRiskTier {
    if name == "mcp_schema" {
        ToolRiskTier::Tier0ReadOnly
    } else {
        classify_tool_risk(name, parsed_args)
    }
}

/// Evaluates `PreToolUse` workspace hooks across all effective hook roots, aborting immediately on
/// cancellation.
#[cfg(feature = "desktop-host")]
async fn run_pre_tool_hooks(
    ctx: &BatchContext<'_, '_>,
    raw_name: &str,
    tool_name: &str,
    parsed_args: &Value,
) -> (Vec<PathBuf>, Option<String>, bool) {
    let hook_roots = crate::agent_approvals::resolve_hook_roots_for_call(
        ctx.catalog.effective_hook_roots(),
        raw_name,
        parsed_args,
    );
    let mut cancelled = false;
    let mut hook_blocked = None;
    for ws in &hook_roots {
        hook_blocked = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(ctx.cancel_flag) => {
                cancelled = true;
                Some("Cancelled by user before tool execution.".to_owned())
            }
            verdict = pre_tool_hook_verdict(ctx.storage, ctx.events_tx, ws, tool_name) => verdict,
        };
        if hook_blocked.is_some() {
            break;
        }
    }
    (hook_roots, hook_blocked, cancelled)
}

async fn dispatch_cancellable(
    ctx: &BatchContext<'_, '_>,
    refreshed_token: Option<Box<CapabilityToken>>,
    assistant_node_id: Option<&str>,
    call: &StoredToolCall,
    risk: ToolRiskTier,
    parsed_args: &Value,
) -> (BistreResult<ToolExecutionOutput>, bool) {
    let effective_catalog = refreshed_token.map(|tok| {
        let mut cloned = ctx.catalog.clone();
        cloned.capability_token = Some(*tok);
        cloned
    });
    let dispatch_catalog = effective_catalog.as_ref().unwrap_or(ctx.catalog);
    tokio::select! {
        biased;
        () = crate::providers::until_cancelled(ctx.cancel_flag) => {
            (Err(err_stream("cancelled")), true)
        }
        res = dispatch_with_progress(
            ctx.storage,
            ctx.services,
            dispatch_catalog,
            ctx.helper,
            ctx.events_tx,
            ctx.thread_id,
            ctx.run_id,
            assistant_node_id,
            call,
            risk,
            parsed_args,
        ) => (res, false),
    }
}
