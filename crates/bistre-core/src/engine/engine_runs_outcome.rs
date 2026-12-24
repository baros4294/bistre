//! Stream success, billing settlement, and auto-continuation handling for
//! [`super::engine_runs::DurableRun`].

use super::engine_runs::{DurableRun, PendingSteering, PreparedStep};
use crate::context::turn_context::cache_metrics::total_prompt_tokens_for_dialect;
use crate::continuation::{IncompleteReason, MAX_AUTO_CONTINUATIONS, classify_incomplete};
use crate::engine::background_resume::{BackgroundResumeCtx, cancel_background_server_job};
use crate::engine::continuation_plan::{ContinuationPlan, ContinuationTier};
use crate::engine::continuation_segments::record_hop_segment;
use crate::engine::run_machine::continuation::plan_hop_continuation;
use crate::engine::run_machine::{RunEvent, RunMachineState, StreamHopResult};
use crate::events::{emit_diag_logged, note_write};
use crate::{DiagnosticKey, MoneyMicros, providers};

impl DurableRun<'_> {
    pub(super) async fn handle_stream_ok(
        &mut self,
        state: &RunMachineState,
        step: &mut PreparedStep,
        (request_id, step_rec_id, elapsed_ms): (&str, Option<&str>, i64),
        mut res: providers::StreamOutcome,
    ) -> RunEvent {
        let (cost_known, cost_delta, pending_wallet) =
            self.record_step_usage_and_spend(step, request_id, step_rec_id, elapsed_ms, &mut res);
        let mut combined = self.stitch_hop_outcome(step, res);
        let step_incomplete = classify_incomplete(&combined);
        if let Some(plan) = self
            .maybe_queue_auto_continuation(state, step, &mut combined, step_incomplete)
            .await
        {
            self.settle_pending_wallet(pending_wallet);
            return RunEvent::StreamCompleted(StreamHopResult {
                cost_delta,
                incomplete_reason: step_incomplete,
                continuation_plan: Some(plan),
                ..StreamHopResult::default()
            });
        }
        let (paused_turn, abnormal_stop) =
            self.classify_finish_diagnostics(&combined, step_incomplete);
        let pending_tool_calls = if combined.cancelled {
            Vec::new()
        } else {
            combined.tool_calls.clone()
        };
        let effective_paused = paused_turn && !combined.cancelled;
        let will_gate = state.will_gate_tools(&pending_tool_calls, effective_paused);
        let run_completion = if will_gate {
            None
        } else {
            self.terminal_completion_for_step(
                state,
                step,
                &pending_tool_calls,
                effective_paused,
                abnormal_stop,
                combined.cancelled,
                step_incomplete,
                cost_delta,
            )
        };
        let strip = will_gate || combined.cancelled;
        let (committed_id, commit_fail) = self.commit_reply_if_nonempty(
            Some(step),
            request_id,
            elapsed_ms,
            cost_known,
            &mut combined,
            strip,
            run_completion,
            pending_wallet,
        );
        self.reset_turn_wal();
        if committed_id.is_none()
            && let Some(fail_key) = commit_fail
        {
            return RunEvent::steering(false, false, Some(fail_key));
        }
        let check_steering = !will_gate
            && !combined.cancelled
            && self.queue_post_commit_work(
                state,
                step,
                committed_id.as_deref(),
                !pending_tool_calls.is_empty(),
                (effective_paused, abnormal_stop),
            );
        RunEvent::StreamCompleted(StreamHopResult {
            assistant_node_id: committed_id,
            pending_tool_calls,
            paused_turn: effective_paused,
            cancelled: combined.cancelled,
            cost_delta,
            incomplete_reason: step_incomplete,
            continuation_plan: None,
            check_steering,
        })
    }

    fn stitch_hop_outcome(
        &mut self,
        step: &PreparedStep,
        res: providers::StreamOutcome,
    ) -> providers::StreamOutcome {
        let origin = crate::run_commit::fallback_origin(
            self.provider,
            self.model,
            step.replay_ctx.system_hash.clone(),
            step.replay_ctx.tools_hash.clone(),
        );
        let mut combined = record_hop_segment(
            &mut self.accumulated_res,
            res,
            origin,
            step.store_enabled,
            step.active_continuation_plan.as_ref(),
            self.services.now_unix_ms(),
        );
        if !combined.tool_calls.is_empty()
            && combined.dropped_incomplete_tool_calls
            && step.store_enabled
        {
            self.disable_chain_next_step = true;
            combined.store_enabled = false;
        }
        combined
    }

    fn queue_post_commit_work(
        &mut self,
        state: &RunMachineState,
        step: &PreparedStep,
        committed_id: Option<&str>,
        has_tools: bool,
        (effective_paused, abnormal_stop): (bool, bool),
    ) -> bool {
        if has_tools {
            let ctx = (
                step.tool_catalog.clone(),
                step.estimated_input_tokens,
                step.ctx_window,
            );
            self.pending_tool_ctx = Some(ctx);
        } else if effective_paused {
            if let Some(asst_id) = committed_id {
                asst_id.clone_into(&mut self.current_parent_id);
                self.resume_paused = true;
            }
        } else if state.failed_key.is_none() {
            self.pending_steering = Some(PendingSteering::AfterReply {
                committed_assistant_id: committed_id.map(ToOwned::to_owned),
                goal_offered: crate::goal::tools_wire_has_goal_complete(&step.tools_wire),
                abnormal_stop,
            });
            return true;
        }
        false
    }

    pub(super) fn emit_diagnostic_logged(&self, key: DiagnosticKey, detail_code: Option<String>) {
        let tid = Some(self.thread_id.to_owned());
        emit_diag_logged(self.storage, self.events_tx, tid, key, detail_code);
    }

    fn record_step_usage_and_spend(
        &mut self,
        step: &mut PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        res: &mut providers::StreamOutcome,
    ) -> (
        bool,
        MoneyMicros,
        Option<crate::run_commit::PendingWalletSettlement>,
    ) {
        self.retry_started = None;
        step.extra_reservations.clear();
        crate::turn_context::finalize_step_metrics(
            self.storage,
            self.services,
            self.events_tx,
            self.provider,
            self.model,
            self.run_id,
            self.is_local,
            step.estimated_input_tokens,
            res,
        );
        let snap = self.services.pricing.snapshot();
        let rates = step
            .prov_adv
            .resolve_rates(self.model, snap.lookup(&self.scope, self.model));
        let cost = providers::estimate_cost_micros(self.provider, rates, &res.usage);
        res.usage.estimated_cost_micros = cost.unwrap_or(MoneyMicros::ZERO);
        self.any_cost_known |= cost.is_some();
        let u = &res.usage;
        let prompt = total_prompt_tokens_for_dialect(self.provider.dialect, u);
        let ctx = if u.initial_input_tokens > 0 {
            u.initial_input_tokens
                .saturating_add(u.output_tokens)
                .saturating_add(u.reasoning_tokens)
        } else {
            prompt
        };
        if ctx > 0 {
            self.last_ctx_tokens = ctx;
        }
        self.cum_in_tokens = self.cum_in_tokens.saturating_add(prompt);
        self.cum_cached_tokens = self.cum_cached_tokens.saturating_add(u.cached_input_tokens);
        self.cum_out_tokens = self.cum_out_tokens.saturating_add(u.output_tokens);
        let wallet =
            self.build_step_spend_settlement(step, request_id, step_rec_id, elapsed_ms, res);
        (cost.is_some(), res.usage.estimated_cost_micros, wallet)
    }

    fn build_step_spend_settlement(
        &self,
        step: &mut PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        res: &providers::StreamOutcome,
    ) -> Option<crate::run_commit::PendingWalletSettlement> {
        let (status, settle_status) = if res.cancelled {
            ("cancelled", "cancelled")
        } else {
            ("completed", "settled")
        };
        if let Some(id) = step_rec_id {
            let (i, o) = (res.usage.input_tokens, res.usage.output_tokens);
            let out = format!("{{\"input_tokens\":{i},\"output_tokens\":{o}}}");
            let r =
                self.storage
                    .complete_run_step(id.to_owned(), status.to_owned(), out, elapsed_ms);
            note_write("run_step_complete", r);
        }
        let u = &res.usage;
        let billed = (u.input_tokens
            | u.output_tokens
            | u.reasoning_tokens
            | u.cached_input_tokens
            | u.cache_creation_input_tokens
            | u.cache_creation_1h_input_tokens
            | u.output_image_tokens
            | u.output_audio_tokens
            | u.web_searches
            | u.code_sessions)
            > 0;
        let billable = billed
            || res.dispatched
            || !res.full_text.trim().is_empty()
            || !res.thinking_text.trim().is_empty()
            || !res.tool_calls.is_empty()
            || !res.media.is_empty();
        billable.then(|| crate::run_commit::PendingWalletSettlement {
            reservation: step.reservation.take(),
            request_id: request_id.to_owned(),
            usage: res.usage,
            settle_status,
        })
    }

    fn settle_pending_wallet(&self, wallet: Option<crate::run_commit::PendingWalletSettlement>) {
        if let Some(w) = wallet {
            let (st, tx, tid) = (self.storage, self.events_tx, self.thread_id);
            w.settle(st, tx, tid, &self.provider.id, self.model);
        }
    }

    async fn maybe_queue_auto_continuation(
        &mut self,
        state: &RunMachineState,
        step: &PreparedStep,
        combined: &mut providers::StreamOutcome,
        step_incomplete: Option<IncompleteReason>,
    ) -> Option<ContinuationPlan> {
        let reason = step_incomplete?;
        let _still_persistent = crate::goal::reconcile_live_persistent_mode(
            self.storage,
            self.events_tx,
            self.thread_id,
            &mut self.persistent_mode,
        );
        if !self.persistent_mode || combined.cancelled {
            return None;
        }
        let rem = step
            .ctx_window
            .map(|w| w.saturating_sub(step.estimated_input_tokens));
        let can_chain = step.prov_adv.use_stateful_chaining && !self.disable_chain_next_step;
        let plan = plan_hop_continuation(&self.continuation_inputs(
            state,
            combined,
            reason,
            &step.prov_adv,
            (
                state.auto_continue_count,
                step.store_enabled,
                rem,
                can_chain,
            ),
        ));
        if plan.tier == ContinuationTier::Stop {
            return None;
        }
        if self.services.stream_transport.is_none()
            && step.prov_adv.background_long_decode
            && step.store_enabled
            && !matches!(plan.tier, ContinuationTier::Tier1AServerChain { .. })
            && let Some(sid) = combined.provider_response_id.as_deref()
        {
            let bg_ctx = BackgroundResumeCtx {
                client: &self.services.http,
                dialect: self.provider.dialect,
                base: self.provider.base_url.trim_end_matches('/'),
                auth: step.prov_adv.auth_mode,
                keys: self.keys,
                effort: &step.step_gen_params.reasoning_effort,
                allow_insecure_http: step.prov_adv.allow_insecure_http,
                include_gemini_api_revision: true,
                cancel_flag: self.cancel_flag,
            };
            cancel_background_server_job(&bg_ctx, sid).await;
        }
        let step_num = state.auto_continue_count.saturating_add(1);
        self.emit_diagnostic_logged(
            DiagnosticKey::ProviderAutoContinuing,
            Some(format!("{step_num}/{MAX_AUTO_CONTINUATIONS}")),
        );
        self.accumulated_res = Some(std::mem::take(combined));
        Some(plan)
    }

    fn classify_finish_diagnostics(
        &self,
        combined: &providers::StreamOutcome,
        step_incomplete: Option<IncompleteReason>,
    ) -> (bool, bool) {
        if let Some(reason) = step_incomplete {
            self.emit_diagnostic_logged(
                reason.diagnostic_key(),
                reason.detail_code().map(ToOwned::to_owned),
            );
            return (false, true);
        }
        match combined.finish {
            Some(crate::finish::FinishKind::Refusal) => {
                self.emit_diagnostic_logged(DiagnosticKey::ProviderReplyRefused, None);
                (false, true)
            }
            Some(crate::finish::FinishKind::PauseTurn) => (true, false),
            _ => (false, false),
        }
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Shared atomic assistant reply commit wrapper on DurableRun."
    )]
    pub(super) fn commit_reply_if_nonempty(
        &mut self,
        step: Option<&PreparedStep>,
        request_id: &str,
        elapsed_ms: i64,
        cost_known: bool,
        combined: &mut providers::StreamOutcome,
        strip_unexecuted_tools: bool,
        run_completion: Option<bistre_storage::AtomicRunCompletion>,
        pending_wallet: Option<crate::run_commit::PendingWalletSettlement>,
    ) -> (Option<String>, Option<String>) {
        let manual_src = self.manual_continue_source_id.take();
        if combined.full_text.trim().is_empty()
            && combined.thinking_text.trim().is_empty()
            && combined.tool_calls.is_empty()
            && combined.media.is_empty()
        {
            self.settle_pending_wallet(pending_wallet);
            return (None, None);
        }
        let origin = combined.origin.clone().unwrap_or_else(|| {
            let (sys, tools) = step.map_or_else(Default::default, |s| {
                (
                    s.replay_ctx.system_hash.clone(),
                    s.replay_ctx.tools_hash.clone(),
                )
            });
            crate::run_commit::fallback_origin(self.provider, self.model, sys, tools)
        });
        let store_enabled = combined.store_enabled;
        let has_completion = run_completion.is_some();
        let mut commit_fail = None;
        let committed = crate::run_commit::commit_assistant_reply(
            &crate::run_commit::AssistantCommitArgs {
                storage: self.storage,
                services: self.services,
                events_tx: self.events_tx,
                thread_id: self.thread_id,
                run_id: self.run_id,
                parent_id: &self.current_parent_id,
                provider: self.provider,
                model: self.model,
                request_id,
                origin,
                store_enabled,
                elapsed_ms,
                cost_known,
                manual_continue_source_id: manual_src.as_deref(),
                strip_unexecuted_tools,
                run_completion,
            },
            combined,
            pending_wallet,
            &mut commit_fail,
        );
        if committed.is_some() && has_completion {
            self.run_finalized_in_commit = true;
        }
        (committed, commit_fail)
    }

    pub(super) fn resolve_tool_steer(&mut self, state: &RunMachineState) -> RunEvent {
        let mut step_idx = state.step_index;
        let turn = crate::turn_context::RunTurn {
            storage: self.storage,
            events_tx: self.events_tx,
            thread_id: self.thread_id,
            run_id: self.run_id,
            total_cost: state.total_cost,
        };
        let next_step = state.step_index.saturating_add(1);
        let lane = Some(bistre_protocol::SteeringLane::Steer);
        if let Some(next) = turn.take_steering_in_lane(&self.current_parent_id, &mut step_idx, lane)
        {
            return self.apply_steering_event(next, next_step);
        }
        let res = crate::engine::run_machine::transitions::record_step_advance_metadata(
            self.storage,
            self.run_id,
            next_step,
            state.total_cost,
        );
        note_write("agent_run_update", res);
        RunEvent::steering(true, false, None)
    }

    pub(super) fn apply_steering_event(
        &mut self,
        next: crate::turn_context::Steering,
        next_step_index: u32,
    ) -> RunEvent {
        use crate::turn_context::Steering as S;
        match next {
            S::Continue {
                parent_id,
                stream_node_id,
            } => {
                self.reset_turn_wal();
                self.current_parent_id = parent_id;
                self.current_stream_node_id = stream_node_id;
                self.last_ui_step_index = next_step_index;
                RunEvent::steering(true, false, None)
            }
            S::Done => RunEvent::steering(false, false, None),
            S::Failed(key) => RunEvent::steering(false, false, key),
        }
    }
}
