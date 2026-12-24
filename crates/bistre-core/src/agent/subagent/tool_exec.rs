//! Subagent tool execution: approval broker routing for Tier-1/Tier-2 worker tools,
//! scheduler build-env propagation (`CARGO_BUILD_JOBS`, `CARGO_TARGET_DIR`), and workspace tool dispatch.

use std::{
    ffi::OsStr,
    sync::{Arc, atomic::Ordering},
    time::Duration,
};

use bistre_protocol::{
    BistreResult, GenerationParams, MoneyMicros, NodeRecord, ToolApprovalDecision, ToolRiskTier,
    TrustPreset, lock_or_recover,
};
use serde_json::Value;

use crate::agent::delegate::HelperContext;
use crate::agent::shell_prefix_allowlist::{
    record_approval_grants, register_pending_approval, resolve_shell_approval_context,
};
use crate::engine::run_machine::{RunEvent, RunMachineState};
use crate::mcp::mcp_cancel::{CancelBridgeGuard, CancellationToken};
use crate::{
    agent::agent_approvals::wait_for_decision,
    agent::agent_tools::{ToolPermission, always_asks},
};
use crate::{
    agent::subagent::runner::{ChildStopScope, Helper, cancelled},
    events::emit_logged,
    replay_policy::StoredToolCall,
    tool_spill::{err_invalid, err_not_found, err_step_limit, err_tier},
    tools::ToolExecutionOutput,
};

async fn await_stop_or_interrupt(
    parent: &std::sync::atomic::AtomicBool,
    stop: &std::sync::atomic::AtomicBool,
    interrupt: &std::sync::atomic::AtomicBool,
    notify: &tokio::sync::Notify,
) {
    let notified = notify.notified();
    tokio::pin!(notified);
    let poll = async {
        while !parent.load(Ordering::SeqCst)
            && !stop.load(Ordering::SeqCst)
            && !interrupt.load(Ordering::SeqCst)
        {
            tokio::time::sleep(Duration::from_millis(25)).await;
        }
    };
    tokio::select! {
        () = &mut notified => {}
        () = poll => {}
    }
}

impl Helper<'_> {
    /// Books one helper request's real cost in place of its reservation, including `thinking_text`
    /// in fallback output token estimation.
    pub(crate) fn settle_helper_reservation(
        &self,
        reservation: crate::wallet::SpendReservation,
        adv: &crate::provider_prefs::ProviderAdvancedPrefs,
        res: &crate::wire_stream::StreamOutcome,
        (scope, est_in, step): (&str, u64, u32),
    ) -> BistreResult<MoneyMicros> {
        let (provider, model) = (self.ctx.provider, self.ctx.model);
        let counted = [res.full_text.as_str(), res.thinking_text.as_str()]
            .into_iter()
            .chain(res.tool_calls.iter().map(|c| c.arguments_json.as_str()))
            .map(|t| crate::compaction::estimate_tokens_for_model(t, Some(model)))
            .fold(0_u64, u64::saturating_add);
        let (usage, _) = crate::wallet::billable_usage(&res.usage, est_in, counted);
        let rates = self.services.pricing.snapshot();
        let rates = rates.lookup(&crate::registry::CatalogScope::of(provider), model);
        let eff = adv.resolve_rates(model, rates);
        let cost = crate::providers::estimate_cost_micros(provider, eff, &usage)
            .unwrap_or(MoneyMicros::ZERO);
        let status = if res.cancelled {
            "cancelled"
        } else {
            "settled"
        };
        let key = crate::engine::run_machine::llm_step_idempotency_key(scope, step, 0, 0);
        let (in_tok, out_tok) = (usage.input_tokens, usage.output_tokens);
        reservation.settle_for_request(Some(key), cost, in_tok, out_tok, status.to_owned())?;
        Ok(cost)
    }

    pub(crate) async fn wait_stop_or_interrupt(&self, stop_scope: &ChildStopScope<'_>) {
        await_stop_or_interrupt(
            self.ctx.cancel_flag,
            stop_scope.stop,
            stop_scope.interrupt,
            stop_scope.notify,
        )
        .await;
    }

    /// Streams one helper completion with combined parent cancel, per-child stop notify, and deadline.
    pub(crate) async fn stream_with_combined_cancel(
        &self,
        history: &[NodeRecord],
        helper_gen: GenerationParams,
        options: &crate::providers::StreamRequestOptions<'_>,
        stop_scope: &ChildStopScope<'_>,
        remaining: Duration,
    ) -> BistreResult<crate::wire_stream::StreamOutcome> {
        let replay_req = self.services.stream_transport.as_ref().map(|_| {
            crate::run_machine::replay::build_subagent_request(
                (stop_scope.scope, self.thread_id),
                (self.ctx.provider, self.ctx.model),
                &self.cfg.system_prompt,
                history,
                options,
            )
        });
        let stream_fut = async {
            if let (Some(transport), Some(req)) = (&self.services.stream_transport, &replay_req) {
                return transport.stream_turn(req).await;
            }
            crate::providers::stream_completion_with_options(
                &self.services.http,
                self.ctx.provider,
                self.ctx.keys,
                self.ctx.model,
                &self.cfg.system_prompt,
                history,
                helper_gen,
                Some(&self.services.data_dir),
                options,
                &stop_scope.combined,
                |_| {},
                |_| {},
            )
            .await
        };
        tokio::select! {
            res = stream_fut => res,
            () = self.wait_stop_or_interrupt(stop_scope) => {
                stop_scope.combined.store(true, Ordering::SeqCst);
                Err(cancelled())
            }
            () = tokio::time::sleep(remaining) => {
                stop_scope.combined.store(true, Ordering::SeqCst);
                Err(err_step_limit("helper_deadline"))
            }
        }
    }

    fn build_tool_cancel_token(
        &self,
        stop_scope: &ChildStopScope<'_>,
    ) -> (CancellationToken, CancelBridgeGuard) {
        let token = CancellationToken::new();
        if self.is_cancelled(stop_scope) || stop_scope.is_interrupted() {
            token.cancel();
            return (token, CancelBridgeGuard(None));
        }
        let (parent, stop, interrupt, notify, tok_c) = (
            Arc::clone(self.ctx.cancel_flag),
            Arc::clone(stop_scope.stop),
            Arc::clone(stop_scope.interrupt),
            Arc::clone(stop_scope.notify),
            token.clone(),
        );
        let handle = tokio::spawn(async move {
            await_stop_or_interrupt(&parent, &stop, &interrupt, &notify).await;
            tok_c.cancel();
        })
        .abort_handle();
        (token, CancelBridgeGuard(Some(handle)))
    }

    /// Executes a single attenuated subagent tool call through the shared tool executor,
    /// supporting nested `agent_delegate`, `subagent_control`, MCP tools, workspace tools,
    /// and cancellable `shell` with scheduler build-env propagation.
    pub(crate) async fn execute_subagent_tool_call(
        &self,
        machine: &mut RunMachineState,
        call: &StoredToolCall,
        stop_scope: &ChildStopScope<'_>,
    ) -> BistreResult<ToolExecutionOutput> {
        let name = call.name.as_str();
        let allowed = self
            .tools
            .canonical_schemas
            .iter()
            .any(|s| s.get("name").and_then(Value::as_str) == Some(name));
        let raw = Some(call.arguments_json.trim())
            .filter(|s| !s.is_empty())
            .unwrap_or("{}");
        let args: Value = serde_json::from_str(raw).map_err(|_| err_invalid("args_json"))?;
        let risk = crate::tools::classify_tool_risk(name, &args);
        if !allowed
            || risk == ToolRiskTier::Tier3Blocked
            || (self.tools.read_only && risk != ToolRiskTier::Tier0ReadOnly)
        {
            return Err(err_tier("helper_tool_not_allowed"));
        }
        self.approve_tool_call(machine, call, (raw, &args), risk, stop_scope)
            .await?;
        self.enforce_pre_tool_hooks(name, &args, stop_scope).await?;
        let child_run_id = self.sub_run_id.unwrap_or(&self.child_run_id);
        let child_ctx = HelperContext { ..*self.ctx };
        match name {
            "shell" => self.execute_shell(&args, stop_scope).await,
            "agent_delegate" => {
                Box::pin(crate::delegate::run_helpers(
                    self.storage,
                    self.services,
                    self.events_tx,
                    self.tools,
                    &child_ctx,
                    self.thread_id,
                    child_run_id,
                    &args,
                ))
                .await
            }
            "subagent_control" => crate::agent::subagent::control::dispatch_subagent_control_tool(
                self.storage,
                self.services,
                self.events_tx,
                &child_ctx,
                self.tools,
                self.thread_id,
                child_run_id,
                &args,
            ),
            "subagent_worktree" => {
                crate::agent::subagent::worktree_ops::dispatch_subagent_worktree_tool(
                    self.storage,
                    self.services,
                    self.events_tx,
                    self.thread_id,
                    child_run_id,
                    &args,
                )
                .await
            }
            _ => {
                let (cancel, _guard) = self.build_tool_cancel_token(stop_scope);
                let scope = format!("{}:helper{}", self.thread_id, self.index);
                crate::agent::agent_tools::dispatch_single_tool(
                    self.storage,
                    self.services,
                    self.tools,
                    &scope,
                    child_run_id,
                    None,
                    name,
                    &args,
                    None,
                    &cancel,
                )
                .await
            }
        }
    }

    async fn execute_shell(
        &self,
        args: &Value,
        stop_scope: &ChildStopScope<'_>,
    ) -> BistreResult<ToolExecutionOutput> {
        let ws = self
            .tools
            .workspace_root
            .as_deref()
            .ok_or_else(|| err_not_found("no_workspace"))?;
        let (cmd, timeout) = crate::agent_tools::parse_shell_args(args)?;
        let _permit = if crate::agent::subagent::AdaptiveScheduler::is_heavy_build_command(cmd) {
            Some(
                self.services
                    .subagent_scheduler
                    .acquire_build_permit()
                    .await,
            )
        } else {
            None
        };
        let jobs;
        let mut env_pairs: Vec<(&str, &OsStr)> = Vec::new();
        if let Some(env) = self.cfg.build_env.as_ref() {
            jobs = env.cargo_build_jobs.to_string();
            env_pairs.push(("CARGO_BUILD_JOBS", OsStr::new(&jobs)));
            env_pairs.push(("CARGO_TARGET_DIR", env.cargo_target_dir.as_os_str()));
        }
        let (cancel, _guard) = self.build_tool_cancel_token(stop_scope);
        crate::tools::shell_progress::tool_shell_with_progress_and_env(
            ws,
            cmd,
            timeout,
            None,
            &env_pairs,
            Some(&cancel),
        )
        .await
    }

    async fn request_interactive_permit(
        &self,
        machine: &mut RunMachineState,
        call: &StoredToolCall,
        (raw_args, parsed_args): (&str, &Value),
        (risk, allowlist_prefix): (ToolRiskTier, Option<&str>),
        stop_scope: &ChildStopScope<'_>,
    ) -> BistreResult<crate::agent::approval::ToolExecutionPermit> {
        let child_id = self.sub_run_id.unwrap_or(&self.child_run_id);
        let (st, svc, tx) = (self.storage, &self.services, self.events_tx);
        let (key, rx, request) = register_pending_approval(
            &svc.pending_approvals,
            (self.thread_id, child_id, &call.call_id),
            (
                &call.name,
                raw_args,
                risk,
                allowlist_prefix.map(str::to_owned),
            ),
        );
        self.step_machine(machine, RunEvent::ToolApprovalRequested);
        emit_logged(st, tx, Some(self.thread_id.to_owned()), request);
        let (response, cancelled_waiting) =
            wait_for_decision(rx, &stop_scope.combined, &svc.wake).await;
        lock_or_recover(&svc.pending_approvals, "pending_approvals").remove(&key);
        let cancelled = cancelled_waiting || stop_scope.stop.load(Ordering::SeqCst);
        self.step_machine(machine, RunEvent::ToolApprovalResolved { cancelled });
        match response.decision {
            ToolApprovalDecision::ApproveOnce | ToolApprovalDecision::ApproveForThread => {
                record_approval_grants(
                    st,
                    &svc.thread_auto_approvals,
                    self.thread_id,
                    &call.name,
                    parsed_args,
                    risk,
                    self.tools.workspace_root.as_deref(),
                    allowlist_prefix,
                    &response,
                );
                Ok(svc.broker.issue(self.thread_id, &call.name, parsed_args))
            }
            ToolApprovalDecision::Deny | ToolApprovalDecision::Stop => {
                if response.decision == ToolApprovalDecision::Stop {
                    stop_scope.stop.store(true, Ordering::SeqCst);
                } else if !cancelled_waiting {
                    lock_or_recover(&svc.thread_auto_approvals, "approval_memory").deny(
                        child_id,
                        &call.name,
                        parsed_args,
                    );
                }
                Err(err_tier("helper_tool_denied"))
            }
        }
    }

    async fn enforce_pre_tool_hooks(
        &self,
        tool_name: &str,
        args: &Value,
        stop_scope: &ChildStopScope<'_>,
    ) -> BistreResult<()> {
        for ws in crate::agent_approvals::resolve_hook_roots_for_call(
            self.tools.effective_hook_roots(),
            tool_name,
            args,
        ) {
            let verdict = if self.is_cancelled(stop_scope) {
                None
            } else {
                tokio::select! {
                    biased;
                    () = stop_scope.notify.notified() => None,
                    () = crate::providers::until_cancelled(self.ctx.cancel_flag) => None,
                    v = crate::agent_tools::pre_tool_hook_verdict(self.storage, self.events_tx, &ws, tool_name) => Some(v),
                }
            };
            let Some(verdict) = verdict else {
                stop_scope.combined.store(true, Ordering::SeqCst);
                return Err(cancelled());
            };
            if let Some(msg) = verdict {
                tracing::warn!(tool = tool_name, reason = %msg, "subagent tool blocked by pre-tool hook");
                return Err(err_tier("helper_hook_blocked"));
            }
        }
        Ok(())
    }

    pub(super) async fn approve_tool_call(
        &self,
        machine: &mut RunMachineState,
        call: &StoredToolCall,
        (raw_args, parsed_args): (&str, &Value),
        risk: ToolRiskTier,
        stop_scope: &ChildStopScope<'_>,
    ) -> BistreResult<()> {
        let child_id = self.sub_run_id.unwrap_or(&self.child_run_id);
        let (tool_name, explicit_perm) =
            crate::mcp::agent_dispatch::effective_policy_tool(self.tools, &call.name, parsed_args);
        if self.tools.trust_preset == TrustPreset::Off
            || explicit_perm == Some(ToolPermission::Off)
            || (self.tools.policy_unreadable && risk != ToolRiskTier::Tier0ReadOnly)
        {
            return Err(err_tier("helper_tool_policy_blocked"));
        }
        let primary_ws = self.tools.workspace_root.as_deref();
        let (chat_granted, denied_earlier) = {
            let mem = lock_or_recover(&self.services.thread_auto_approvals, "approval_memory");
            (
                mem.is_granted(self.thread_id, tool_name, parsed_args, primary_ws),
                mem.was_denied(child_id, tool_name, parsed_args),
            )
        };
        if denied_earlier {
            return Err(err_tier("helper_tool_denied_earlier"));
        }
        let shell_ctx = resolve_shell_approval_context(
            self.storage,
            tool_name,
            risk,
            parsed_args,
            primary_ws,
            self.tools.trust_preset,
            explicit_perm,
            always_asks(tool_name),
            chat_granted,
        );
        let broker = &self.services.broker;
        let permit = if shell_ctx.auto_approve {
            broker.issue(self.thread_id, tool_name, parsed_args)
        } else {
            let rp = (risk, shell_ctx.eligible_allowlist_prefix.as_deref());
            self.request_interactive_permit(machine, call, (raw_args, parsed_args), rp, stop_scope)
                .await?
        };
        broker.claim(&permit, self.thread_id, tool_name, parsed_args)
    }
}
