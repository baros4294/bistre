//! Runs one assistant turn's tool calls: approval, permits, hooks, and paired tool results (split out of `agent_tools.rs`).

use crate::agent::tool_prefetch::prefetch_parallel_reads;
use crate::agent::{RunApprovalPolicy, UnattendedApproval};
use crate::agent_tools::{
    ActiveToolCatalog, ApprovalKey, ToolPermission, always_asks, dispatch_with_progress,
    parse_tool_arguments, permission_key, pre_tool_hook_verdict, run_post_tool_hooks,
    wait_for_decision,
};
use crate::durability::{
    PostDispatchCommit, ToolPreDispatchInput, begin_tool_pre_dispatch, finish_tool_post_dispatch,
};
use crate::engine_runs::StreamServices;
use crate::events::{emit, emit_logged, note_write};
use crate::replay_policy::StoredToolCall;
use crate::tool_spill::spill_off_worker;
use crate::tools::classify_tool_risk;
use bistre_protocol::{
    BistreError, DiagnosticKey, EngineEvent, RunStatus, ToolApprovalDecision, ToolRiskTier,
    TrustPreset, lock_or_recover,
};
use bistre_storage::{AgentRunUpdate, StorageHandle, ToolIntentState, ToolStepSettlement};
use serde_json::{Value, json};
use std::sync::Arc;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;
use tokio::sync::{broadcast, oneshot};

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
                let cut: String = flat.chars().take(117).collect();
                format!("{cut}...")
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

/// Formats the concise 1-line resource meter appended to the end of each tool batch (never to
/// the system prompt, preserving 100% prompt-cache prefix hits).
#[expect(
    clippy::too_many_arguments,
    reason = "Pure formatting helper taking immutable run counters."
)]
pub(crate) fn format_turn_meter(
    turn: u32,
    ctx_tokens: u64,
    ctx_window: Option<u64>,
    cum_in: u64,
    cum_cached: u64,
    cum_out: u64,
    total_cost: bistre_protocol::MoneyMicros,
    show_cost: bool,
    elapsed_secs: u64,
) -> String {
    let fmt_k = |n: u64| -> String {
        if n >= 1_000 {
            format!("{}.{}k", n / 1_000, (n % 1_000) / 100)
        } else {
            n.to_string()
        }
    };
    let ctx_part = match ctx_window.filter(|&w| w > 0) {
        Some(win) => {
            let pct = ctx_tokens.saturating_mul(100) / win;
            format!("ctx {}/{} ({pct}%)", fmt_k(ctx_tokens), fmt_k(win))
        }
        None => format!("ctx {}", fmt_k(ctx_tokens)),
    };
    let cache_pct = cum_cached
        .saturating_mul(100)
        .checked_div(cum_in)
        .unwrap_or(0);
    let cost_part = if show_cost {
        let micros = total_cost.as_micros().max(0);
        let cents = micros / 10_000;
        format!(" | ${}.{:02}", cents / 100, cents % 100)
    } else {
        String::new()
    };
    format!(
        "[meter: turn {turn} | {ctx_part} | in {} ({cache_pct}% cached) out {}{cost_part} | {elapsed_secs}s]",
        fmt_k(cum_in),
        fmt_k(cum_out),
    )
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
    helper: &crate::delegate::HelperContext<'_>,
    run_policy: &RunApprovalPolicy,
    meter_footer: Option<&str>,
) -> ToolBatchOutcome {
    let mut parent_id = assistant_node_id.to_owned();
    let mut any_succeeded = false;
    let mut all_failed = true;
    let mut cancelled = false;
    let mut waiting_for_user = false;
    let mut prefetched = prefetch_parallel_reads(
        storage,
        services,
        catalog,
        cancel_flag,
        thread_id,
        run_id,
        run_policy,
        calls,
    )
    .await;
    let commit_rejected =
        |parent_id: &str, call: &StoredToolCall, risk_tier: ToolRiskTier, output_text: &str| {
            finish_tool_post_dispatch(
                storage,
                events_tx,
                PostDispatchCommit {
                    thread_id,
                    run_id,
                    parent_id,
                    call,
                    risk_tier,
                    intent_state: None,
                    step: ToolStepSettlement::Skip,
                    output_text,
                    is_error: true,
                    media_attachments: Vec::new(),
                    diff_text: None,
                    checkpoint_id: None,
                    duration_ms: 0,
                },
            )
        };
    let last_idx = calls.len().saturating_sub(1);

    for (call_idx, call) in calls.iter().enumerate() {
        let append_meter = |mut text: String| -> String {
            if call_idx == last_idx
                && let Some(meter) = meter_footer
                && !meter.is_empty()
            {
                if !text.is_empty() {
                    text.push('\n');
                }
                text.push_str(meter);
            }
            text
        };
        *run_step_seq = run_step_seq.saturating_add(1);
        // Arguments are parsed once; anything but a JSON object (an empty string means
        // no arguments) is an error result with no permit, never an empty `{}` call.
        let parsed_args: Value = if let Some(args) = parse_tool_arguments(&call.arguments_json) {
            args
        } else {
            parent_id = commit_rejected(
                &parent_id,
                call,
                ToolRiskTier::Tier0ReadOnly,
                "Tool arguments are not valid JSON; the call was not run.",
            );
            continue;
        };
        let risk = if call.name == "mcp_schema" {
            ToolRiskTier::Tier0ReadOnly
        } else {
            classify_tool_risk(&call.name, &parsed_args)
        };

        // Fail-closed checks: cancelled, Tier 3, TrustPreset::Off, or explicit tool Off.
        if waiting_for_user || cancel_flag.load(Ordering::SeqCst) {
            cancelled |= !waiting_for_user;
            let msg = if waiting_for_user {
                "Not run: the run stopped to wait for the user's answer."
            } else {
                "Cancelled by user before tool execution."
            };
            parent_id = commit_rejected(&parent_id, call, risk, msg);
            continue;
        }
        if catalog.read_only && risk != ToolRiskTier::Tier0ReadOnly {
            parent_id = commit_rejected(
                &parent_id,
                call,
                risk,
                "Refused: this chat is in read-only Plan mode, so only tools that read may run.",
            );
            continue;
        }
        let is_mcp_call = catalog.mcp_dispatch.contains_key(&call.name);
        let explicit_perm = catalog
            .permissions
            .get(permission_key(&call.name))
            .or_else(|| {
                is_mcp_call
                    .then(|| catalog.permissions.get("mcp"))
                    .flatten()
            })
            .copied();
        if risk == ToolRiskTier::Tier3Blocked
            || catalog.trust_preset == TrustPreset::Off
            || explicit_perm == Some(ToolPermission::Off)
            || (catalog.policy_unreadable && risk != ToolRiskTier::Tier0ReadOnly)
        {
            parent_id = commit_rejected(
                &parent_id,
                call,
                risk,
                "Tool execution blocked by security policy or trust preset.",
            );
            continue;
        }

        // Determine whether this call needs interactive user approval.
        let primary_ws = catalog.workspace_root.as_deref();
        let (chat_granted, denied_earlier) = {
            let memory = lock_or_recover(&services.thread_auto_approvals, "approval_memory");
            (
                memory.is_granted(thread_id, &call.name, &parsed_args, primary_ws),
                memory.was_denied(run_id, &call.name, &parsed_args),
            )
        };
        if denied_earlier {
            parent_id = commit_rejected(
                &parent_id,
                call,
                risk,
                "Tool call already denied by user earlier in this run.",
            );
            continue;
        }
        let direct_shell = if call.name == "shell" {
            parsed_args
                .get("command")
                .and_then(Value::as_str)
                .and_then(|c| {
                    crate::agent::shell_exec::resolve_direct_shell_invocation(c, primary_ws)
                })
        } else {
            None
        };
        let shell_needs_interpreter = call.name == "shell" && direct_shell.is_none();
        let allowlisted_prefix = direct_shell
            .as_ref()
            .zip(primary_ws)
            .filter(|(inv, ws)| {
                crate::agent::shell_prefix_allowlist::is_shell_prefix_allowlisted(
                    storage,
                    ws,
                    &inv.scope_key,
                )
            })
            .map(|(inv, _)| inv.scope_key.as_str());
        let auto_approve = crate::agent::shell_exec::should_auto_approve_tool(
            &call.name,
            risk,
            catalog.trust_preset,
            explicit_perm,
            always_asks(&call.name),
            chat_granted,
            shell_needs_interpreter,
            allowlisted_prefix,
        );
        let eligible_allowlist_prefix = direct_shell
            .as_ref()
            .filter(|_| {
                primary_ws.is_some()
                    && catalog.trust_preset != TrustPreset::Strict
                    && explicit_perm != Some(ToolPermission::Off)
            })
            .map(|inv| inv.scope_key.clone());

        // A scheduled run follows its job's policy for a call that would wait for approval.
        let unattended = (!auto_approve).then(|| run_policy.decide(&call.name));
        if unattended == Some(UnattendedApproval::Skip) {
            parent_id = commit_rejected(
                &parent_id,
                call,
                risk,
                "Not run: this scheduled run skips actions that need approval.",
            );
            continue;
        }
        let permit = if auto_approve || unattended == Some(UnattendedApproval::RunInSandbox) {
            services.broker.issue(thread_id, &call.name, &parsed_args)
        } else {
            // Pause and request explicit user approval via EngineEvent::ToolApprovalRequested.
            let key = ApprovalKey {
                thread_id: thread_id.to_owned(),
                run_id: run_id.to_owned(),
                call_id: call.call_id.clone(),
            };
            let (tx, rx) = oneshot::channel();
            let request = EngineEvent::ToolApprovalRequested {
                thread_id: thread_id.to_owned(),
                run_id: run_id.to_owned(),
                call_id: call.call_id.clone(),
                tool_name: call.name.clone(),
                arguments_json: call.arguments_json.clone(),
                risk_tier: risk,
                allowlist_prefix: eligible_allowlist_prefix.clone(),
            };
            lock_or_recover(&services.pending_approvals, "pending_approvals").insert(
                key.clone(),
                crate::agent_approvals::PendingApproval {
                    reply: tx,
                    request: request.clone(),
                },
            );
            note_write(
                "agent_run_waiting_approval",
                storage.update_agent_run(
                    run_id.to_owned(),
                    AgentRunUpdate {
                        status: Some(RunStatus::WaitingApproval),
                        ..AgentRunUpdate::default()
                    },
                ),
            );
            emit_logged(storage, events_tx, Some(thread_id.to_owned()), request);
            let (response, cancelled_while_waiting) = {
                let _paused = services.power.pause_for_user();
                emit(
                    events_tx,
                    EngineEvent::PowerStatusChanged {
                        status: services.power.status(),
                    },
                );
                wait_for_decision(rx, cancel_flag, &services.wake).await
            };
            cancelled |= cancelled_while_waiting;
            lock_or_recover(&services.pending_approvals, "pending_approvals").remove(&key);
            note_write(
                "agent_run_resume_running",
                storage.update_agent_run(
                    run_id.to_owned(),
                    AgentRunUpdate {
                        status: Some(RunStatus::Running),
                        ..AgentRunUpdate::default()
                    },
                ),
            );
            emit(
                events_tx,
                EngineEvent::PowerStatusChanged {
                    status: services.power.status(),
                },
            );
            match response.decision {
                ToolApprovalDecision::ApproveOnce => {
                    if response.save_allowlist
                        && let (Some(ws), Some(prefix)) =
                            (primary_ws, eligible_allowlist_prefix.as_deref())
                    {
                        note_write(
                            "save_shell_prefix_allowlist",
                            crate::agent::shell_prefix_allowlist::save_shell_prefix_allowlist_entry(
                                storage, ws, prefix,
                            )
                            .map(|_| ()),
                        );
                    }
                    services.broker.issue(thread_id, &call.name, &parsed_args)
                }
                ToolApprovalDecision::ApproveForThread => {
                    if response.save_allowlist
                        && let (Some(ws), Some(prefix)) =
                            (primary_ws, eligible_allowlist_prefix.as_deref())
                    {
                        note_write(
                            "save_shell_prefix_allowlist",
                            crate::agent::shell_prefix_allowlist::save_shell_prefix_allowlist_entry(
                                storage, ws, prefix,
                            )
                            .map(|_| ()),
                        );
                    }
                    if call.name != "computer_use"
                        && !lock_or_recover(&services.thread_auto_approvals, "approval_memory")
                            .grant(thread_id, &call.name, &parsed_args, risk, primary_ws)
                    {
                        tracing::warn!(
                            key = ?DiagnosticKey::ToolApprovalRequired,
                            detail = "approval_memory_full",
                            "chat grant not remembered; the next identical call asks again"
                        );
                    }
                    services.broker.issue(thread_id, &call.name, &parsed_args)
                }
                ToolApprovalDecision::Deny | ToolApprovalDecision::Stop => {
                    let feedback = response
                        .feedback
                        .as_deref()
                        .map(str::trim)
                        .filter(|s| !s.is_empty())
                        .map(|s| s.chars().take(2000).collect::<String>());
                    let msg =
                        if response.decision == ToolApprovalDecision::Stop {
                            crate::providers::trigger_cancel(cancel_flag);
                            cancelled = true;
                            match feedback {
                                Some(fb) => {
                                    format!(
                                        "Run stopped by user at this tool call. User feedback: {fb}"
                                    )
                                }
                                None => "Run stopped by user at this tool call.".to_owned(),
                            }
                        } else if cancelled {
                            "Cancelled by user while awaiting approval.".to_owned()
                        } else {
                            lock_or_recover(&services.thread_auto_approvals, "approval_memory")
                                .deny(run_id, &call.name, &parsed_args);
                            match feedback {
                                Some(fb) => {
                                    format!("Tool execution denied by user. User feedback: {fb}")
                                }
                                None => "Tool execution denied by user.".to_owned(),
                            }
                        };
                    parent_id = commit_rejected(&parent_id, call, risk, &msg);
                    continue;
                }
            }
        };
        // Claim the one-use, argument-bound permit immediately before dispatch.
        if let Err(err) = services
            .broker
            .claim(&permit, thread_id, &call.name, &parsed_args)
        {
            parent_id = commit_rejected(
                &parent_id,
                call,
                risk,
                &format!("Approval permit rejected: {err}"),
            );
            continue;
        }

        // Emit live running status to the UI ToolTimelineView.
        emit(
            events_tx,
            EngineEvent::ToolExecutionUpdated {
                thread_id: thread_id.to_owned(),
                run_id: run_id.to_owned(),
                call_id: call.call_id.clone(),
                tool_name: call.name.clone(),
                arguments_json: call.arguments_json.clone(),
                risk_tier: risk,
                status: "running".to_owned(),
                summary: running_tool_summary(&call.name, &parsed_args),
                output_text: String::new(),
                diff_text: None,
                checkpoint_id: None,
                duration_ms: 0,
            },
        );
        let started = Instant::now();
        // Pre-tool hooks gate the call across primary + target secondary roots (`A-178`) before
        // committing pre-dispatch state so blocked calls execute one atomic failure write.
        let hook_roots = crate::agent_approvals::resolve_hook_roots_for_call(
            &catalog.workspace_roots,
            &call.name,
            &parsed_args,
        );
        let mut hook_blocked: Option<String> = None;
        for ws in &hook_roots {
            let blocked = tokio::select! {
                biased;
                () = crate::providers::until_cancelled(cancel_flag) => {
                    cancelled = true;
                    Some("Cancelled by user before tool execution.".to_owned())
                }
                verdict = pre_tool_hook_verdict(storage, events_tx, ws, &call.name) => verdict,
            };
            if blocked.is_some() {
                hook_blocked = blocked;
                break;
            }
        }
        if let Some(msg) = hook_blocked {
            let hook_duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(0);
            emit(
                events_tx,
                EngineEvent::ToolExecutionUpdated {
                    thread_id: thread_id.to_owned(),
                    run_id: run_id.to_owned(),
                    call_id: call.call_id.clone(),
                    tool_name: call.name.clone(),
                    arguments_json: call.arguments_json.clone(),
                    risk_tier: risk,
                    status: "failed".to_owned(),
                    summary: msg.clone(),
                    output_text: msg.clone(),
                    diff_text: None,
                    checkpoint_id: None,
                    duration_ms: hook_duration_ms,
                },
            );
            parent_id = finish_tool_post_dispatch(
                storage,
                events_tx,
                PostDispatchCommit {
                    thread_id,
                    run_id,
                    parent_id: &parent_id,
                    call,
                    risk_tier: risk,
                    intent_state: None,
                    step: ToolStepSettlement::InsertFailed {
                        step_index: *run_step_seq,
                        tool_name: call.name.clone(),
                        risk_tier: risk,
                        idempotency_key: format!("{run_id}:tool:{}", call.call_id),
                        input_json: call.arguments_json.clone(),
                        output_json: json!({ "blocked": msg }).to_string(),
                        duration_ms: hook_duration_ms,
                    },
                    output_text: &msg,
                    is_error: true,
                    media_attachments: Vec::new(),
                    diff_text: None,
                    checkpoint_id: None,
                    duration_ms: hook_duration_ms,
                },
            );
            continue;
        }

        let pre_dispatch = match begin_tool_pre_dispatch(
            storage,
            &ToolPreDispatchInput {
                run_id,
                step_index: *run_step_seq,
                call_id: &call.call_id,
                tool_name: &call.name,
                risk_tier: risk,
                arguments_json: &call.arguments_json,
                now_ms: crate::turn_context::utc_now_unix_ms(),
            },
        ) {
            Ok(outcome) => outcome,
            Err(err) => {
                note_write::<()>("tool_pre_dispatch", Err(err));
                parent_id = commit_rejected(
                    &parent_id,
                    call,
                    risk,
                    "Tool execution aborted: durable intent journal unavailable.",
                );
                continue;
            }
        };
        let step_id = pre_dispatch.step_id;
        let replay_safe = pre_dispatch.replay_safe;

        let (exec_res, duration_ms) = if let Some((res, dur)) = prefetched.remove(&call_idx) {
            (res, dur)
        } else {
            let res = tokio::select! {
                biased;
                () = crate::providers::until_cancelled(cancel_flag) => {
                    cancelled = true;
                    Err(BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "cancelled"))
                }
                r = async {
                    if call.name == "computer_use" {
                        services
                            .host_actions
                            .execute(events_tx, cancel_flag, thread_id, run_id, &parsed_args)
                            .await
                    } else {
                        dispatch_with_progress(
                            storage,
                            services,
                            catalog,
                            helper,
                            events_tx,
                            thread_id,
                            run_id,
                            call,
                            risk,
                            &parsed_args,
                        )
                        .await
                    }
                } => r,
            };
            (
                res,
                i64::try_from(started.elapsed().as_millis()).unwrap_or(0),
            )
        };

        match exec_res {
            Ok(out) => {
                crate::diag_log::record(
                    if out.ok { "info" } else { "warn" },
                    "tool",
                    &format!("name={} ok={} duration_ms={duration_ms}", call.name, out.ok),
                );
                let spilled = spill_off_worker(
                    &services.data_dir,
                    thread_id,
                    &call.call_id,
                    &out.output_text,
                )
                .await;
                let committed_text = append_meter(spilled.clone());
                if out.ok {
                    any_succeeded = true;
                    all_failed = false;
                    waiting_for_user |= call.name == "ask_user";
                }
                for ws in &hook_roots {
                    run_post_tool_hooks(storage, ws, &call.name, cancel_flag).await;
                }
                let step_status = if out.ok { "completed" } else { "failed" };
                let intent_state = if out.ok {
                    ToolIntentState::Completed
                } else {
                    ToolIntentState::Failed
                };
                let step = step_id.map_or(ToolStepSettlement::Skip, |id| {
                    ToolStepSettlement::UpdateExisting {
                        step_id: id,
                        status: step_status.to_owned(),
                        output_json: json!({ "summary": out.summary, "ok": out.ok }).to_string(),
                        duration_ms,
                    }
                });
                emit(
                    events_tx,
                    EngineEvent::ToolExecutionUpdated {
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
                crate::diag_log::record(
                    "warn",
                    "tool",
                    &format!(
                        "name={} err={} detail={} duration_ms={duration_ms}",
                        call.name,
                        err.key.as_key(),
                        err.detail_code.as_deref().unwrap_or("")
                    ),
                );
                let err_text = format!("Tool `{}` failed: {err}", call.name);
                let step = step_id.map_or(ToolStepSettlement::Skip, |id| {
                    ToolStepSettlement::UpdateExisting {
                        step_id: id,
                        status: "failed".to_owned(),
                        output_json:
                            json!({ "error": err.key.as_key(), "detail": err.detail_code })
                                .to_string(),
                        duration_ms,
                    }
                });
                emit(
                    events_tx,
                    EngineEvent::ToolExecutionUpdated {
                        thread_id: thread_id.to_owned(),
                        run_id: run_id.to_owned(),
                        call_id: call.call_id.clone(),
                        tool_name: call.name.clone(),
                        arguments_json: call.arguments_json.clone(),
                        risk_tier: risk,
                        status: "failed".to_owned(),
                        summary: err_text.clone(),
                        output_text: err_text.clone(),
                        diff_text: None,
                        checkpoint_id: None,
                        duration_ms,
                    },
                );
                parent_id = finish_tool_post_dispatch(
                    storage,
                    events_tx,
                    PostDispatchCommit {
                        thread_id,
                        run_id,
                        parent_id: &parent_id,
                        call,
                        risk_tier: risk,
                        intent_state: Some(end_state),
                        step,
                        output_text: &err_text,
                        is_error: true,
                        media_attachments: Vec::new(),
                        diff_text: None,
                        checkpoint_id: None,
                        duration_ms,
                    },
                );
            }
        }
    }

    ToolBatchOutcome {
        last_node_id: parent_id,
        any_succeeded,
        all_failed: !calls.is_empty() && all_failed,
        cancelled,
        waiting_for_user,
    }
}

#[cfg(test)]
#[path = "tool_batch_commit_tests.rs"]
mod commit_tests;
