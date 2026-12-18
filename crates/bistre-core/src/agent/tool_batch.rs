//! Runs one assistant turn's tool calls: approval, permits, hooks, and paired tool results (split out of `agent_tools.rs`).

use crate::agent::{RunApprovalPolicy, UnattendedApproval};
use crate::agent_tools::{
    ActiveToolCatalog, ApprovalKey, ToolPermission, always_asks, commit_tool_result_node,
    dispatch_with_progress, parse_tool_arguments, permission_key, pre_tool_hook_verdict,
    run_post_tool_hooks, wait_for_decision,
};
use crate::engine_runs::StreamServices;
use crate::events::{emit, emit_logged, note_write};
use crate::replay_policy::StoredToolCall;
use crate::tool_spill::spill_off_worker;
use crate::tools::classify_tool_risk;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, RunStatus, RunStepKind,
    ToolApprovalDecision, ToolRiskTier, TrustPreset, lock_or_recover,
};
use bistre_storage::{AgentRunUpdate, StorageHandle};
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

/// Pre-executes the leading contiguous run of auto-approved read-only calls (`read`, `grep`,
/// `glob`, `web_fetch`, `web_search`) concurrently when `calls.len() >= 2` and no pre-tool
/// workspace hooks are active, returning `(index -> (result, duration_ms))`.
async fn prefetch_parallel_reads(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    catalog: &ActiveToolCatalog,
    cancel_flag: &Arc<AtomicBool>,
    thread_id: &str,
    run_id: &str,
    calls: &[StoredToolCall],
) -> std::collections::HashMap<usize, (BistreResult<crate::tools::ToolExecutionOutput>, i64)> {
    let mut out = std::collections::HashMap::new();
    if calls.len() < 2
        || catalog.trust_preset == TrustPreset::Off
        || catalog.trust_preset == TrustPreset::Strict
        || cancel_flag.load(Ordering::SeqCst)
    {
        return out;
    }
    if catalog
        .workspace_root
        .as_deref()
        .is_some_and(|ws| std::fs::symlink_metadata(ws.join(".bistre").join("hooks.json")).is_ok())
    {
        return out;
    }
    let mut ready: Vec<(usize, StoredToolCall, Value)> = Vec::new();
    for (idx, call) in calls.iter().enumerate() {
        if !matches!(
            call.name.as_str(),
            "read" | "grep" | "glob" | "web_fetch" | "web_search"
        ) {
            break;
        }
        let Some(args) = parse_tool_arguments(&call.arguments_json) else {
            break;
        };
        if classify_tool_risk(&call.name, &args) != ToolRiskTier::Tier0ReadOnly {
            break;
        }
        let explicit_perm = catalog.permissions.get(permission_key(&call.name)).copied();
        if matches!(
            explicit_perm,
            Some(ToolPermission::Off | ToolPermission::Ask)
        ) {
            break;
        }
        let denied = lock_or_recover(&services.thread_auto_approvals, "approval_memory")
            .was_denied(run_id, &call.name, &args);
        if denied {
            break;
        }
        let permit = services.broker.issue(thread_id, &call.name, &args);
        if services
            .broker
            .claim(&permit, thread_id, &call.name, &args)
            .is_err()
        {
            break;
        }
        ready.push((idx, call.clone(), args));
    }
    if ready.len() < 2 {
        return out;
    }
    let mut join_set = tokio::task::JoinSet::new();
    for (idx, call, args) in ready {
        let storage_c = Arc::clone(storage);
        let services_c = services.clone();
        let catalog_c = catalog.clone();
        let tid_c = thread_id.to_owned();
        let rid_c = run_id.to_owned();
        join_set.spawn(async move {
            let started = Instant::now();
            let res = crate::agent_tools::dispatch_read_only_prefetch(
                &storage_c,
                &services_c,
                &catalog_c,
                &tid_c,
                &rid_c,
                &call.name,
                &args,
            )
            .await;
            let dur = i64::try_from(started.elapsed().as_millis()).unwrap_or(0);
            (idx, res, dur)
        });
    }
    loop {
        tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => {
                join_set.abort_all();
                break;
            }
            next = join_set.join_next() => match next {
                Some(Ok((idx, res, dur))) => {
                    out.insert(idx, (res, dur));
                }
                Some(Err(_)) => {}
                None => break,
            }
        }
    }
    out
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
        calls,
    )
    .await;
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
            parent_id = commit_tool_result_node(
                storage,
                events_tx,
                thread_id,
                run_id,
                &parent_id,
                call,
                ToolRiskTier::Tier0ReadOnly,
                "Tool arguments are not valid JSON; the call was not run.",
                true,
                Vec::new(),
                None,
                None,
                0,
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
            parent_id = commit_tool_result_node(
                storage,
                events_tx,
                thread_id,
                run_id,
                &parent_id,
                call,
                risk,
                if waiting_for_user {
                    "Not run: the run stopped to wait for the user's answer."
                } else {
                    "Cancelled by user before tool execution."
                },
                true,
                Vec::new(),
                None,
                None,
                0,
            );
            continue;
        }
        if catalog.read_only && risk != ToolRiskTier::Tier0ReadOnly {
            parent_id = commit_tool_result_node(
                storage,
                events_tx,
                thread_id,
                run_id,
                &parent_id,
                call,
                risk,
                "Refused: this chat is in read-only Plan mode, so only tools that read may run.",
                true,
                Vec::new(),
                None,
                None,
                0,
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
            parent_id = commit_tool_result_node(
                storage,
                events_tx,
                thread_id,
                run_id,
                &parent_id,
                call,
                risk,
                "Tool execution blocked by security policy or trust preset.",
                true,
                Vec::new(),
                None,
                None,
                0,
            );
            continue;
        }

        // Determine whether this call needs interactive user approval.
        let (chat_granted, denied_earlier) = {
            let memory = lock_or_recover(&services.thread_auto_approvals, "approval_memory");
            (
                memory.is_granted(thread_id, &call.name, &parsed_args),
                memory.was_denied(run_id, &call.name, &parsed_args),
            )
        };
        if denied_earlier {
            parent_id = commit_tool_result_node(
                storage,
                events_tx,
                thread_id,
                run_id,
                &parent_id,
                call,
                risk,
                "Tool call already denied by user earlier in this run.",
                true,
                Vec::new(),
                None,
                None,
                0,
            );
            continue;
        }
        // Every `computer_use` call requires fresh per-call user approval (never auto-approved).
        let auto_approve = if call.name == "computer_use" {
            false
        } else if call.name == "ask_user" {
            true
        } else {
            match explicit_perm {
                Some(ToolPermission::Allow) if always_asks(&call.name) => {
                    chat_granted || catalog.trust_preset == TrustPreset::UnchainedSandbox
                }
                Some(ToolPermission::Allow) => catalog.trust_preset != TrustPreset::Strict,
                Some(ToolPermission::Ask) => chat_granted,
                Some(ToolPermission::Off) => false,
                None => {
                    chat_granted
                        || (risk == ToolRiskTier::Tier0ReadOnly
                            && catalog.trust_preset != TrustPreset::Strict)
                        || (matches!(
                            risk,
                            ToolRiskTier::Tier1ReversibleEdit
                                | ToolRiskTier::Tier2ExternalSideEffect
                        ) && catalog.trust_preset == TrustPreset::UnchainedSandbox)
                }
            }
        };

        // A scheduled run follows its job's policy for a call that would wait for approval.
        let unattended = (!auto_approve).then(|| run_policy.decide(&call.name));
        if unattended == Some(UnattendedApproval::Skip) {
            parent_id = commit_tool_result_node(
                storage,
                events_tx,
                thread_id,
                run_id,
                &parent_id,
                call,
                risk,
                "Not run: this scheduled run skips actions that need approval.",
                true,
                Vec::new(),
                None,
                None,
                0,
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
            let (decision, cancelled_while_waiting) = {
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
            match decision {
                ToolApprovalDecision::ApproveOnce => {
                    services.broker.issue(thread_id, &call.name, &parsed_args)
                }
                ToolApprovalDecision::ApproveForThread => {
                    if call.name != "computer_use"
                        && !lock_or_recover(&services.thread_auto_approvals, "approval_memory")
                            .grant(thread_id, &call.name, &parsed_args, risk)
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
                    let msg =
                        if decision == ToolApprovalDecision::Stop {
                            crate::providers::trigger_cancel(cancel_flag);
                            cancelled = true;
                            "Run stopped by user at this tool call."
                        } else if cancelled {
                            "Cancelled by user while awaiting approval."
                        } else {
                            lock_or_recover(&services.thread_auto_approvals, "approval_memory")
                                .deny(run_id, &call.name, &parsed_args);
                            "Tool execution denied by user."
                        };
                    parent_id = commit_tool_result_node(
                        storage,
                        events_tx,
                        thread_id,
                        run_id,
                        &parent_id,
                        call,
                        risk,
                        msg,
                        true,
                        Vec::new(),
                        None,
                        None,
                        0,
                    );
                    continue;
                }
            }
        };
        // Claim the one-use, argument-bound permit immediately before dispatch.
        if let Err(err) = services
            .broker
            .claim(&permit, thread_id, &call.name, &parsed_args)
        {
            parent_id = commit_tool_result_node(
                storage,
                events_tx,
                thread_id,
                run_id,
                &parent_id,
                call,
                risk,
                &format!("Approval permit rejected: {err}"),
                true,
                Vec::new(),
                None,
                None,
                0,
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
        let step_rec = note_write(
            "run_step_tool_call",
            storage.record_run_step(
                run_id.to_owned(),
                *run_step_seq,
                RunStepKind::ToolCall,
                call.name.clone(),
                risk,
                format!("{run_id}:tool:{}", call.call_id),
                "running".to_owned(),
                call.arguments_json.clone(),
                "{}".to_owned(),
                0,
                None,
            ),
        );

        let started = Instant::now();
        // Pre-tool hooks gate the call: unapproved, failing, or unrunnable hooks block it.
        if let Some(ws) = &catalog.workspace_root {
            let blocked = tokio::select! {
                biased;
                () = crate::providers::until_cancelled(cancel_flag) => {
                    cancelled = true;
                    Some("Cancelled by user before tool execution.".to_owned())
                }
                verdict = pre_tool_hook_verdict(storage, events_tx, ws, &call.name) => verdict,
            };
            if let Some(msg) = blocked {
                let hook_duration_ms = i64::try_from(started.elapsed().as_millis()).unwrap_or(0);
                if let Some(ref st) = step_rec {
                    note_write(
                        "run_step_tool_hook_blocked",
                        storage.complete_run_step(
                            st.id.clone(),
                            "failed".to_owned(),
                            json!({ "blocked": msg }).to_string(),
                            hook_duration_ms,
                        ),
                    );
                }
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
                parent_id = commit_tool_result_node(
                    storage,
                    events_tx,
                    thread_id,
                    run_id,
                    &parent_id,
                    call,
                    risk,
                    &msg,
                    true,
                    Vec::new(),
                    None,
                    None,
                    hook_duration_ms,
                );
                continue;
            }
        }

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
                if let Some(ws) = &catalog.workspace_root {
                    run_post_tool_hooks(storage, ws, &call.name, cancel_flag).await;
                }
                if let Some(ref st) = step_rec {
                    note_write(
                        "run_step_tool_complete",
                        storage.complete_run_step(
                            st.id.clone(),
                            if out.ok { "completed" } else { "failed" }.to_owned(),
                            json!({ "summary": out.summary, "ok": out.ok }).to_string(),
                            duration_ms,
                        ),
                    );
                }
                emit(
                    events_tx,
                    EngineEvent::ToolExecutionUpdated {
                        thread_id: thread_id.to_owned(),
                        run_id: run_id.to_owned(),
                        call_id: call.call_id.clone(),
                        tool_name: call.name.clone(),
                        arguments_json: call.arguments_json.clone(),
                        risk_tier: out.risk_tier,
                        status: if out.ok { "completed" } else { "failed" }.to_owned(),
                        summary: out.summary.clone(),
                        output_text: spilled,
                        diff_text: out.diff_text.clone(),
                        checkpoint_id: out.checkpoint_id.clone(),
                        duration_ms,
                    },
                );
                parent_id = commit_tool_result_node(
                    storage,
                    events_tx,
                    thread_id,
                    run_id,
                    &parent_id,
                    call,
                    out.risk_tier,
                    &committed_text,
                    !out.ok,
                    out.media_attachments,
                    out.diff_text,
                    out.checkpoint_id,
                    duration_ms,
                );
            }
            Err(err) => {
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
                if let Some(ref st) = step_rec {
                    note_write(
                        "run_step_tool_failed",
                        storage.complete_run_step(
                            st.id.clone(),
                            "failed".to_owned(),
                            json!({ "error": err.key.as_key(), "detail": err.detail_code })
                                .to_string(),
                            duration_ms,
                        ),
                    );
                }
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
                parent_id = commit_tool_result_node(
                    storage,
                    events_tx,
                    thread_id,
                    run_id,
                    &parent_id,
                    call,
                    risk,
                    &err_text,
                    true,
                    Vec::new(),
                    None,
                    None,
                    duration_ms,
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
