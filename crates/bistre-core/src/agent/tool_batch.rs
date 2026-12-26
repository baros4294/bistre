//! Runs one assistant turn's tool calls: approval, permits, hooks, and paired tool results (split out of `agent_tools.rs`).

use crate::agent::shell_prefix_allowlist::{
    append_approval_feedback, format_rejection_with_feedback, record_approval_grants,
    resolve_shell_approval_context,
};
use crate::agent::tool_prefetch::prefetch_parallel_reads;
use crate::agent::{RunApprovalPolicy, UnattendedApproval};
use crate::agent_tools::{
    ActiveToolCatalog, always_asks, dispatch_with_progress, parse_tool_arguments,
    pre_tool_hook_verdict, run_post_tool_hooks, wait_for_decision,
};
use crate::durability::{
    PostDispatchCommit, ToolPreDispatchInput, begin_tool_pre_dispatch, finish_tool_post_dispatch,
};
use crate::engine::run_machine::RunEvent;
use crate::engine::run_machine::interpreter::LiveRunStepper;
use crate::engine_runs::StreamServices;
use crate::events::{emit, emit_logged, note_write};
use crate::replay_policy::StoredToolCall;
use crate::tool_spill::err_stream;
use crate::tool_spill::spill_off_worker;
use crate::tools::classify_tool_risk;
use bistre_protocol::{EngineEvent, ToolApprovalDecision, ToolRiskTier, lock_or_recover};
use bistre_storage::{StorageHandle, ToolIntentState, ToolStepSettlement};
use serde_json::{Value, json};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;
use tokio::sync::broadcast;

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

/// Builds a single-line human-readable running summary from a tool name and parsed arguments.
pub(crate) fn running_tool_summary(name: &str, args: &Value) -> String {
    for key in ["path", "from", "pattern", "command", "url", "query"] {
        if let Some(raw) = args.get(key).and_then(Value::as_str) {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            let flat: String = trimmed.split_whitespace().collect::<Vec<_>>().join(" ");
            let preview = if flat.chars().count() > 120 {
                format!("{}...", flat.chars().take(117).collect::<String>())
            } else {
                flat
            };
            if name == "read" && key == "path" {
                let start = args.get("start_line").and_then(Value::as_u64);
                let end = args.get("end_line").and_then(Value::as_u64);
                return match (start, end) {
                    (Some(s), Some(e)) => format!("read {preview} L{s}-{e}"),
                    (Some(s), None) => format!("read {preview} L{s}+"),
                    _ => format!("read {preview}"),
                };
            }
            return format!("{name} {preview}");
        }
    }
    format!("Running {name}")
}

pub(crate) use crate::turn_context::format_turn_meter;

/// Outcome of executing all tool calls emitted in one ephemeral subagent step.
#[derive(Debug)]
pub(crate) struct SubagentToolBatchOutcome {
    pub outputs: Vec<String>,
    pub cancelled: bool,
}

/// Ensures a pending approval map entry is removed and the parent run's approval wait state is
/// resolved through `AgentRunMachine` even if `wait_for_decision` is dropped by cancellation or
/// `SUBAGENT_TIMEOUT`.
struct PendingApprovalGuard<'a, 'b> {
    pending: &'a crate::agent_approvals::PendingApprovalMap,
    events_tx: &'a broadcast::Sender<EngineEvent>,
    power: &'a crate::power::PowerCoordinator,
    run_stepper: Option<&'a LiveRunStepper<'b>>,
    approval_stop_flag: &'a Arc<AtomicBool>,
    key: Option<crate::agent_approvals::ApprovalKey>,
    entered_waiting: bool,
}

impl PendingApprovalGuard<'_, '_> {
    fn resolve(mut self, cancelled: bool) {
        if let Some(key) = self.key.take() {
            lock_or_recover(self.pending, "pending_approvals").remove(&key);
        }
        if self.entered_waiting {
            self.entered_waiting = false;
            if let Some(stepper) = self.run_stepper {
                stepper.step_event(RunEvent::ToolApprovalResolved { cancelled });
            }
            let status = self.power.status();
            emit(self.events_tx, EngineEvent::PowerStatusChanged { status });
        }
    }
}

impl Drop for PendingApprovalGuard<'_, '_> {
    fn drop(&mut self) {
        if let Some(key) = self.key.take() {
            lock_or_recover(self.pending, "pending_approvals").remove(&key);
        }
        if self.entered_waiting {
            self.entered_waiting = false;
            if let Some(stepper) = self.run_stepper {
                let cancelled = self.approval_stop_flag.load(Ordering::SeqCst);
                stepper.step_event(RunEvent::ToolApprovalResolved { cancelled });
            }
            let status = self.power.status();
            emit(self.events_tx, EngineEvent::PowerStatusChanged { status });
        }
    }
}

enum ToolAuthOutcome<'a> {
    Authorized {
        tool_name: &'a str,
        approval_feedback: Option<String>,
        refreshed_token: Option<Box<bistre_protocol::CapabilityToken>>,
        cancelled: bool,
    },
    Rejected {
        message: String,
        cancelled: bool,
    },
}

/// Runs the shared policy, trust-preset, `ToolApprovalBroker`, and interactive approval gate for
/// a single tool call.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable handles keep tool authorization deterministic and shared across parent and subagent."
)]
#[expect(
    clippy::too_many_lines,
    reason = "Single linear fail-closed authorization and approval-wait sequence."
)]
async fn authorize_tool_call<'a>(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    cancel_flag: &Arc<AtomicBool>,
    approval_stop_flag: &Arc<AtomicBool>,
    catalog: &'a ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    call: &'a StoredToolCall,
    parsed_args: &Value,
    risk: ToolRiskTier,
    run_policy: &RunApprovalPolicy,
    run_stepper: Option<&LiveRunStepper<'_>>,
    skip_approval_for_prefetch: bool,
) -> ToolAuthOutcome<'a> {
    let (tool_name, explicit_perm) =
        crate::mcp::agent_dispatch::effective_policy_tool(catalog, &call.name, parsed_args);
    let verified = match services.broker.verify_tool_capability(
        catalog,
        thread_id,
        run_id,
        tool_name,
        risk,
        parsed_args,
        services.now_unix_ms(),
    ) {
        Ok(v) => v,
        Err(err) => {
            let message = if catalog.read_only && risk != ToolRiskTier::Tier0ReadOnly {
                "Refused: this chat is in read-only Plan mode, so only tools that read may run."
                    .to_owned()
            } else {
                format!("Tool execution blocked by security policy (capability sandbox): {err}")
            };
            return ToolAuthOutcome::Rejected {
                message,
                cancelled: false,
            };
        }
    };

    let primary_ws = verified
        .claims()
        .workspace_roots
        .first()
        .map(std::path::PathBuf::as_path);
    let trust_preset = verified.claims().trust_preset;
    let (chat_granted, denied_earlier) = {
        let memory = lock_or_recover(&services.thread_auto_approvals, "approval_memory");
        (
            memory.is_granted(thread_id, tool_name, parsed_args, primary_ws),
            memory.was_denied(run_id, tool_name, parsed_args),
        )
    };
    if denied_earlier {
        return ToolAuthOutcome::Rejected {
            message: "Tool call already denied by user earlier in this run.".to_owned(),
            cancelled: false,
        };
    }
    let shell_ctx = resolve_shell_approval_context(
        storage,
        tool_name,
        risk,
        parsed_args,
        primary_ws,
        trust_preset,
        explicit_perm,
        always_asks(tool_name, parsed_args),
        chat_granted,
    );
    let unattended = (!shell_ctx.auto_approve).then(|| run_policy.decide(tool_name));
    if unattended == Some(UnattendedApproval::Skip) {
        return ToolAuthOutcome::Rejected {
            message: "Not run: this scheduled run skips actions that need approval.".to_owned(),
            cancelled: false,
        };
    }
    if skip_approval_for_prefetch {
        return ToolAuthOutcome::Authorized {
            tool_name,
            approval_feedback: None,
            refreshed_token: None,
            cancelled: false,
        };
    }

    let mut cancelled = false;
    let (permit, approval_feedback, refreshed_token) = if shell_ctx.auto_approve
        || unattended == Some(UnattendedApproval::RunInSandbox)
    {
        (
            services.broker.issue(thread_id, tool_name, parsed_args),
            None,
            None,
        )
    } else {
        let (key, rx, request) = crate::agent::shell_prefix_allowlist::register_pending_approval(
            &services.pending_approvals,
            (thread_id, run_id, &call.call_id),
            (
                tool_name,
                &call.arguments_json,
                risk,
                shell_ctx.eligible_allowlist_prefix.clone(),
            ),
        );
        let mut pending_guard = PendingApprovalGuard {
            pending: &services.pending_approvals,
            events_tx,
            power: &services.power,
            run_stepper,
            approval_stop_flag,
            key: Some(key),
            entered_waiting: false,
        };
        if let Some(stepper) = run_stepper {
            stepper.step_event(RunEvent::ToolApprovalRequested);
        }
        pending_guard.entered_waiting = true;
        emit_logged(storage, events_tx, Some(thread_id.to_owned()), request);
        let (response, cancelled_while_waiting) = {
            let _paused = services.power.pause_for_user();
            let status = services.power.status();
            emit(events_tx, EngineEvent::PowerStatusChanged { status });
            wait_for_decision(rx, cancel_flag, &services.wake).await
        };
        cancelled |= cancelled_while_waiting;
        let resolved_cancelled = response.decision == ToolApprovalDecision::Stop
            || approval_stop_flag.load(Ordering::SeqCst);
        pending_guard.resolve(resolved_cancelled);
        match response.decision {
            ToolApprovalDecision::ApproveOnce | ToolApprovalDecision::ApproveForThread => {
                record_approval_grants(
                    storage,
                    &services.thread_auto_approvals,
                    thread_id,
                    tool_name,
                    parsed_args,
                    risk,
                    primary_ws,
                    shell_ctx.eligible_allowlist_prefix.as_deref(),
                    &response,
                );
                let Some(existing_token) = catalog.capability_token.as_ref() else {
                    return ToolAuthOutcome::Rejected {
                        message: "Approved capability reissue failed: missing token.".to_owned(),
                        cancelled,
                    };
                };
                let mode = match crate::turn_context::load_thread_mode(storage, thread_id) {
                    Ok(m) => m,
                    Err(err) => {
                        return ToolAuthOutcome::Rejected {
                            message: format!("Approved capability reissue failed: {err}"),
                            cancelled,
                        };
                    }
                };
                let mut fresh_catalog = match crate::turn_context::resolve_turn_tool_catalog_strict(
                    storage, thread_id, mode,
                ) {
                    Ok(c) => c,
                    Err(err) => {
                        return ToolAuthOutcome::Rejected {
                            message: format!("Approved capability reissue failed: {err}"),
                            cancelled,
                        };
                    }
                };
                if let Some(root) = &run_policy.sandbox {
                    fresh_catalog.workspace_root = Some(root.clone());
                    fresh_catalog.workspace_roots = vec![root.clone()];
                }
                let refreshed = match services.broker.reissue_approved_capability(
                    storage,
                    &fresh_catalog,
                    existing_token,
                    thread_id,
                    run_id,
                    format!("{run_id}:approved:{}", call.call_id),
                    services.now_unix_ms(),
                ) {
                    Ok(tok) => Some(Box::new(tok)),
                    Err(err) => {
                        return ToolAuthOutcome::Rejected {
                            message: format!("Approved capability reissue failed: {err}"),
                            cancelled,
                        };
                    }
                };
                (
                    services.broker.issue(thread_id, tool_name, parsed_args),
                    response.feedback,
                    refreshed,
                )
            }
            ToolApprovalDecision::Deny | ToolApprovalDecision::Stop => {
                let is_stop = response.decision == ToolApprovalDecision::Stop;
                let base = if is_stop {
                    crate::providers::trigger_cancel(cancel_flag);
                    crate::providers::trigger_cancel(approval_stop_flag);
                    cancelled = true;
                    "Run stopped by user at this tool call."
                } else if cancelled {
                    "Cancelled by user while awaiting approval."
                } else {
                    lock_or_recover(&services.thread_auto_approvals, "approval_memory").deny(
                        run_id,
                        tool_name,
                        parsed_args,
                    );
                    "Tool execution denied by user."
                };
                let msg = format_rejection_with_feedback(
                    base,
                    response.feedback.as_deref(),
                    !cancelled || is_stop,
                );
                return ToolAuthOutcome::Rejected {
                    message: msg,
                    cancelled,
                };
            }
        }
    };
    if let Err(err) = services
        .broker
        .claim(&permit, thread_id, tool_name, parsed_args)
    {
        return ToolAuthOutcome::Rejected {
            message: format!("Approval permit rejected: {err}"),
            cancelled,
        };
    }
    ToolAuthOutcome::Authorized {
        tool_name,
        approval_feedback,
        refreshed_token,
        cancelled,
    }
}

/// Evaluates `PreToolUse` workspace hooks across all effective hook roots, aborting immediately on
/// cancellation.
async fn run_pre_tool_hooks(
    storage: &Arc<StorageHandle>,
    events_tx: &broadcast::Sender<EngineEvent>,
    cancel_flag: &Arc<AtomicBool>,
    catalog: &ActiveToolCatalog,
    raw_name: &str,
    tool_name: &str,
    parsed_args: &Value,
) -> (Vec<std::path::PathBuf>, Option<String>, bool) {
    let hook_roots = crate::agent_approvals::resolve_hook_roots_for_call(
        catalog.effective_hook_roots(),
        raw_name,
        parsed_args,
    );
    let mut cancelled = false;
    let mut hook_blocked = None;
    for ws in &hook_roots {
        hook_blocked = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => {
                cancelled = true;
                Some("Cancelled by user before tool execution.".to_owned())
            }
            verdict = pre_tool_hook_verdict(storage, events_tx, ws, tool_name) => verdict,
        };
        if hook_blocked.is_some() {
            break;
        }
    }
    (hook_roots, hook_blocked, cancelled)
}

/// Executes every tool call emitted by an ephemeral subagent step through the shared parent
/// policy, approval, hook, and dispatch pipeline without writing parent conversation nodes.
#[expect(
    clippy::too_many_arguments,
    reason = "Mirrors execute_tool_batch handles for shared policy/hook/dispatch execution."
)]
pub(crate) async fn execute_subagent_tool_batch(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    cancel_flag: &Arc<AtomicBool>,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    calls: &[StoredToolCall],
    helper: &crate::agent::spawn_subagent::HelperContext<'_, '_>,
    run_policy: &RunApprovalPolicy,
    allowed_tools: &[String],
) -> SubagentToolBatchOutcome {
    let mut outputs = Vec::with_capacity(calls.len());
    let mut cancelled = false;
    for call in calls {
        if cancelled || cancel_flag.load(Ordering::SeqCst) {
            cancelled = true;
            outputs.push(format!("[{} cancelled]: Cancelled by user.", call.name));
            continue;
        }
        if !allowed_tools.iter().any(|a| a == &call.name) {
            outputs.push(format!(
                "[tool {} denied: outside subagent allowlist]",
                call.name
            ));
            continue;
        }
        let Some(parsed_args) = parse_tool_arguments(&call.arguments_json) else {
            outputs.push(format!(
                "[{} error]: Tool arguments are not valid JSON; the call was not run.",
                call.name
            ));
            continue;
        };
        let risk = classify_tool_risk(&call.name, &parsed_args);
        let (tool_name, approval_feedback, refreshed_token) = match authorize_tool_call(
            storage,
            services,
            events_tx,
            cancel_flag,
            helper.approval_stop_flag,
            catalog,
            thread_id,
            run_id,
            call,
            &parsed_args,
            risk,
            run_policy,
            helper.run_stepper,
            false,
        )
        .await
        {
            ToolAuthOutcome::Authorized {
                tool_name,
                approval_feedback,
                refreshed_token,
                cancelled: auth_cancelled,
            } => {
                cancelled |= auth_cancelled;
                (tool_name, approval_feedback, refreshed_token)
            }
            ToolAuthOutcome::Rejected {
                message,
                cancelled: auth_cancelled,
            } => {
                cancelled |= auth_cancelled;
                outputs.push(format!("[{} denied]: {message}", call.name));
                continue;
            }
        };
        let (hook_roots, hook_blocked, hook_cancelled) = run_pre_tool_hooks(
            storage,
            events_tx,
            cancel_flag,
            catalog,
            &call.name,
            tool_name,
            &parsed_args,
        )
        .await;
        cancelled |= hook_cancelled;
        if let Some(msg) = hook_blocked {
            outputs.push(format!("[{} blocked]: {msg}", call.name));
            continue;
        }
        let effective_catalog = refreshed_token.map(|tok| {
            let mut c = catalog.clone();
            c.capability_token = Some(*tok);
            c
        });
        let dispatch_catalog = effective_catalog.as_ref().unwrap_or(catalog);
        let exec_res = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => {
                cancelled = true;
                Err(err_stream("cancelled"))
            }
            r = dispatch_with_progress(
                storage,
                services,
                dispatch_catalog,
                helper,
                events_tx,
                thread_id,
                run_id,
                None,
                call,
                risk,
                &parsed_args,
            ) => r,
        };
        match exec_res {
            Ok(mut out) => {
                for ws in &hook_roots {
                    run_post_tool_hooks(storage, ws, tool_name, cancel_flag).await;
                }
                let spilled =
                    finalize_tool_output(&services.data_dir, thread_id, &call.call_id, &mut out)
                        .await;
                let text = append_approval_feedback(spilled, approval_feedback.as_deref());
                outputs.push(format!("[{}]: {text}", call.name));
            }
            Err(err) => {
                outputs.push(format!("[{} error]: {}", call.name, err.key.as_key()));
            }
        }
    }
    SubagentToolBatchOutcome { outputs, cancelled }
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

/// Executes every tool call emitted by an assistant turn, enforcing `TrustPreset`,
/// `ToolApprovalBroker` permits, `ReadLedger`, lifecycle hooks, output spilling, and guaranteed
/// `NodeRole::Tool` pairing (even on denial, cancellation, or error).
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable handles keep tool-loop dispatch deterministic and testable."
)]
#[expect(
    clippy::too_many_lines,
    clippy::cognitive_complexity,
    reason = "Linear approval, hook, dispatch, and paired node commit sequence for one tool batch."
)]
pub(crate) async fn execute_tool_batch(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    cancel_flag: &Arc<AtomicBool>,
    catalog: &ActiveToolCatalog,
    thread_id: &str,
    run_id: &str,
    assistant_node_id: &str,
    run_step_seq: &mut u32,
    calls: &[StoredToolCall],
    helper: &crate::agent::spawn_subagent::HelperContext<'_, '_>,
    run_policy: &RunApprovalPolicy,
    meter_footer: Option<&str>,
) -> ToolBatchOutcome {
    let mut parent_id = assistant_node_id.to_owned();
    let mut any_succeeded = false;
    let mut all_failed = true;
    let mut cancelled = false;
    let mut waiting_for_user = false;
    let mut steered = false;
    let mut prefetched = prefetch_parallel_reads(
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

    for (call_idx, call) in calls.iter().enumerate() {
        let commit_failed = |parent_id: &str,
                             risk_tier: ToolRiskTier,
                             intent_state: Option<ToolIntentState>,
                             step: ToolStepSettlement,
                             output_text: &str,
                             duration_ms: i64| {
            finish_tool_post_dispatch(
                storage,
                events_tx,
                PostDispatchCommit {
                    thread_id,
                    run_id,
                    parent_id,
                    call,
                    risk_tier,
                    intent_state,
                    step,
                    output_text,
                    is_error: true,
                    media_attachments: Vec::new(),
                    diff_text: None,
                    checkpoint_id: None,
                    duration_ms,
                },
            )
        };
        let reject = |p: &str, r: ToolRiskTier, out: &str| {
            commit_failed(p, r, None, ToolStepSettlement::Skip, out, 0)
        };
        let prefetched_hit = prefetched.remove(&call_idx);
        *run_step_seq = prefetched_hit
            .as_ref()
            .map_or_else(|| run_step_seq.saturating_add(1), |p| p.step_seq);
        // Arguments are parsed once; anything but a JSON object (an empty string means
        // no arguments) is an error result with no permit, never an empty `{}` call.
        let Some(parsed_args) = parse_tool_arguments(&call.arguments_json) else {
            let msg = "Tool arguments are not valid JSON; the call was not run.";
            parent_id = reject(&parent_id, ToolRiskTier::Tier0ReadOnly, msg);
            continue;
        };
        let risk = if call.name == "mcp_schema" {
            ToolRiskTier::Tier0ReadOnly
        } else {
            classify_tool_risk(&call.name, &parsed_args)
        };

        if !steered && call_idx > 0 && !cancelled && !waiting_for_user {
            steered = crate::turn_context::has_pending_steer_lane(storage, thread_id);
        }
        // Fail-closed checks: steered, cancelled, Tier 3, TrustPreset::Off, or explicit tool Off.
        if steered || waiting_for_user || cancel_flag.load(Ordering::SeqCst) {
            if !steered && !waiting_for_user {
                cancelled = true;
            }
            let msg = if steered {
                "Skipped: user sent a steering message."
            } else if waiting_for_user {
                "Not run: the run stopped to wait for the user's answer."
            } else {
                "Cancelled by user before tool execution."
            };
            parent_id = if let Some(hit) = prefetched_hit {
                let step = hit
                    .pre_dispatch
                    .step_id
                    .map_or(ToolStepSettlement::Skip, |id| {
                        ToolStepSettlement::UpdateExisting {
                            step_id: id,
                            status: "cancelled".to_owned(),
                            output_json: json!({ "error": msg }).to_string(),
                            duration_ms: hit.duration_ms,
                        }
                    });
                commit_failed(
                    &parent_id,
                    risk,
                    Some(ToolIntentState::Failed),
                    step,
                    msg,
                    hit.duration_ms,
                )
            } else {
                reject(&parent_id, risk, msg)
            };
            continue;
        }
        let (tool_name, approval_feedback, refreshed_token) = match authorize_tool_call(
            storage,
            services,
            events_tx,
            cancel_flag,
            helper.approval_stop_flag,
            catalog,
            thread_id,
            run_id,
            call,
            &parsed_args,
            risk,
            run_policy,
            helper.run_stepper,
            prefetched_hit.is_some(),
        )
        .await
        {
            ToolAuthOutcome::Authorized {
                tool_name,
                approval_feedback,
                refreshed_token,
                cancelled: auth_cancelled,
            } => {
                cancelled |= auth_cancelled;
                (tool_name, approval_feedback, refreshed_token)
            }
            ToolAuthOutcome::Rejected {
                message,
                cancelled: auth_cancelled,
            } => {
                cancelled |= auth_cancelled;
                parent_id = if let Some(hit) = prefetched_hit {
                    let step = hit
                        .pre_dispatch
                        .step_id
                        .map_or(ToolStepSettlement::Skip, |id| {
                            ToolStepSettlement::UpdateExisting {
                                step_id: id,
                                status: "failed".to_owned(),
                                output_json: json!({ "error": message }).to_string(),
                                duration_ms: hit.duration_ms,
                            }
                        });
                    commit_failed(
                        &parent_id,
                        risk,
                        Some(ToolIntentState::Failed),
                        step,
                        &message,
                        hit.duration_ms,
                    )
                } else {
                    reject(&parent_id, risk, &message)
                };
                continue;
            }
        };

        let emit_simple_update =
            |status: &str, summary: String, output_text: String, duration_ms: i64| {
                emit(
                    events_tx,
                    EngineEvent::ToolExecutionUpdated {
                        thread_id: thread_id.to_owned(),
                        run_id: run_id.to_owned(),
                        call_id: call.call_id.clone(),
                        tool_name: call.name.clone(),
                        arguments_json: call.arguments_json.clone(),
                        risk_tier: risk,
                        status: status.to_owned(),
                        summary,
                        output_text,
                        diff_text: None,
                        checkpoint_id: None,
                        duration_ms,
                    },
                );
            };

        // Emit live running status to the UI ToolTimelineView.
        emit_simple_update(
            "running",
            running_tool_summary(&call.name, &parsed_args),
            String::new(),
            0,
        );
        let started = Instant::now();
        // Pre-tool hooks gate the call across primary + target secondary roots before
        // committing pre-dispatch state so blocked calls execute one atomic failure write.
        let (hook_roots, hook_blocked, hook_cancelled) = run_pre_tool_hooks(
            storage,
            events_tx,
            cancel_flag,
            catalog,
            &call.name,
            tool_name,
            &parsed_args,
        )
        .await;
        cancelled |= hook_cancelled;
        if let Some(msg) = hook_blocked {
            let hook_duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(0);
            emit_simple_update("failed", msg.clone(), msg.clone(), hook_duration_ms);
            let (intent_state, step, dur) = if let Some(hit) = prefetched_hit {
                let status = if hook_cancelled {
                    "cancelled"
                } else {
                    "failed"
                };
                let step = hit
                    .pre_dispatch
                    .step_id
                    .map_or(ToolStepSettlement::Skip, |id| {
                        ToolStepSettlement::UpdateExisting {
                            step_id: id,
                            status: status.to_owned(),
                            output_json: json!({ "blocked": msg }).to_string(),
                            duration_ms: hit.duration_ms,
                        }
                    });
                (Some(ToolIntentState::Failed), step, hit.duration_ms)
            } else {
                (
                    None,
                    ToolStepSettlement::InsertFailed {
                        step_index: *run_step_seq,
                        tool_name: call.name.clone(),
                        risk_tier: risk,
                        idempotency_key: format!("{run_id}:tool:{}", call.call_id),
                        input_json: call.arguments_json.clone(),
                        output_json: json!({ "blocked": msg }).to_string(),
                        duration_ms: hook_duration_ms,
                    },
                    hook_duration_ms,
                )
            };
            parent_id = commit_failed(&parent_id, risk, intent_state, step, &msg, dur);
            continue;
        }

        let (pre_dispatch, exec_res, duration_ms) = if let Some(hit) = prefetched_hit {
            (hit.pre_dispatch, hit.outcome, hit.duration_ms)
        } else {
            let pre_dispatch = match begin_tool_pre_dispatch(
                storage,
                &ToolPreDispatchInput {
                    run_id,
                    step_index: *run_step_seq,
                    call_id: &call.call_id,
                    tool_name: &call.name,
                    risk_tier: risk,
                    arguments_json: &call.arguments_json,
                    now_ms: services.now_unix_ms(),
                },
            ) {
                Ok(outcome) => outcome,
                Err(err) => {
                    note_write::<()>("tool_pre_dispatch", Err(err));
                    let msg = "Tool execution aborted: durable intent journal unavailable.";
                    parent_id = reject(&parent_id, risk, msg);
                    continue;
                }
            };
            let effective_catalog = refreshed_token.map(|tok| {
                let mut c = catalog.clone();
                c.capability_token = Some(*tok);
                c
            });
            let dispatch_catalog = effective_catalog.as_ref().unwrap_or(catalog);
            let res = tokio::select! {
                biased;
                () = crate::providers::until_cancelled(cancel_flag) => {
                    cancelled = true;
                    Err(err_stream("cancelled"))
                }
                r = dispatch_with_progress(
                    storage,
                    services,
                    dispatch_catalog,
                    helper,
                    events_tx,
                    thread_id,
                    run_id,
                    Some(assistant_node_id),
                    call,
                    risk,
                    &parsed_args,
                ) => r,
            };
            (
                pre_dispatch,
                res,
                i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
            )
        };
        cancelled |= cancel_flag.load(Ordering::SeqCst);
        let (step_id, replay_safe) = (pre_dispatch.step_id, pre_dispatch.replay_safe);

        let settle_step = |status: &str, output_json: Value| {
            step_id.map_or(ToolStepSettlement::Skip, |id| {
                ToolStepSettlement::UpdateExisting {
                    step_id: id,
                    status: status.to_owned(),
                    output_json: output_json.to_string(),
                    duration_ms,
                }
            })
        };

        match exec_res {
            Ok(mut out) => {
                crate::diag_log::record(
                    if out.ok { "info" } else { "warn" },
                    "tool",
                    &format!("name={} ok={} duration_ms={duration_ms}", call.name, out.ok),
                );
                let spilled =
                    finalize_tool_output(&services.data_dir, thread_id, &call.call_id, &mut out)
                        .await;
                let committed_text =
                    append_approval_feedback(spilled.clone(), approval_feedback.as_deref());
                if out.ok {
                    any_succeeded = true;
                    all_failed = false;
                    waiting_for_user |= matches!(call.name.as_str(), "ask_user" | "exit_plan_mode");
                }
                for ws in &hook_roots {
                    run_post_tool_hooks(storage, ws, tool_name, cancel_flag).await;
                }
                let (step_status, intent_state) = if out.ok {
                    ("completed", ToolIntentState::Completed)
                } else {
                    ("failed", ToolIntentState::Failed)
                };
                let step =
                    settle_step(step_status, json!({ "summary": out.summary, "ok": out.ok }));
                crate::agent::prefix::emit_tool_done_sync_fold(
                    storage,
                    events_tx,
                    thread_id,
                    run_id,
                    call,
                    &parsed_args,
                    &out,
                    step_status,
                    spilled,
                    duration_ms,
                    &mut parent_id,
                );
                parent_id = finish_tool_post_dispatch(
                    storage,
                    events_tx,
                    PostDispatchCommit {
                        thread_id,
                        run_id,
                        parent_id: &parent_id,
                        call,
                        risk_tier: out.risk_tier,
                        intent_state: Some(intent_state),
                        step,
                        output_text: &committed_text,
                        is_error: !out.ok,
                        media_attachments: out.media_attachments,
                        diff_text: out.diff_text,
                        checkpoint_id: out.checkpoint_id,
                        duration_ms,
                    },
                );
            }
            Err(err) => {
                let end_state = if cancelled && !replay_safe {
                    ToolIntentState::Indeterminate
                } else {
                    ToolIntentState::Failed
                };
                let err_detail = err.detail_code.as_deref().unwrap_or("");
                crate::diag_log::record(
                    "warn",
                    "tool",
                    &format!(
                        "name={} err={} detail={err_detail} duration_ms={duration_ms}",
                        call.name,
                        err.key.as_key()
                    ),
                );
                let raw_err = if err.key == bistre_protocol::DiagnosticKey::McpRequestFailed {
                    let server_name = catalog
                        .mcp_dispatch
                        .get(tool_name)
                        .map_or("mcp", |(srv, _)| srv.name.as_str());
                    format!(
                        "Tool `{}` failed:\n{}",
                        call.name,
                        crate::mcp_era::wrap_mcp_result(server_name, tool_name, &err.to_string())
                    )
                } else {
                    format!("Tool `{}` failed: {err}", call.name)
                };
                let err_text = append_approval_feedback(raw_err, approval_feedback.as_deref());
                let step = settle_step(
                    "failed",
                    json!({ "error": err.key.as_key(), "detail": err.detail_code }),
                );
                emit_simple_update("failed", err_text.clone(), err_text.clone(), duration_ms);
                parent_id = commit_failed(
                    &parent_id,
                    risk,
                    Some(end_state),
                    step,
                    &err_text,
                    duration_ms,
                );
            }
        }
    }

    if !steered && !cancelled && !waiting_for_user && !calls.is_empty() {
        steered = crate::turn_context::has_pending_steer_lane(storage, thread_id);
    }

    ToolBatchOutcome {
        last_node_id: parent_id,
        any_succeeded,
        all_failed: !calls.is_empty() && all_failed,
        cancelled,
        waiting_for_user,
        steered,
    }
}

#[cfg(test)]
#[path = "tool_batch_commit_tests.rs"]
mod commit_tests;
