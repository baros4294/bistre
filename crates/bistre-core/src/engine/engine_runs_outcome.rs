//! Stream success, billing settlement, and auto-continuation handling for
//! [`super::engine_runs::DurableRun`].

use bistre_protocol::ProviderDialect;

use super::engine_runs::{DurableRun, PreparedStep, StreamOkOutcome};
use crate::continuation::{IncompleteReason, MAX_AUTO_CONTINUATIONS, classify_incomplete};
use crate::engine::background_resume::{BackgroundResumeCtx, cancel_background_server_job};
use crate::engine::continuation_plan::{ContinuationInputs, ContinuationTier, plan_continuation};
use crate::engine::continuation_segments::record_hop_segment_and_stitch;
use crate::engine::stream_stitch::{
    canonical_tool_batch_signature, detect_tool_cycle, record_tool_batch_signature,
};
use crate::events::{emit_logged, note_write};
use crate::replay_policy::StoredToolCall;
use crate::turn_context::utc_now_unix_ms;
use crate::{DiagnosticKey, EngineEvent, MoneyMicros, providers};

impl DurableRun<'_> {
    pub(super) async fn handle_stream_ok(
        &mut self,
        step: &mut PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        mut res: providers::StreamOutcome,
    ) -> StreamOkOutcome {
        let (cost_known, pending_wallet) =
            self.record_step_usage_and_spend(step, request_id, step_rec_id, elapsed_ms, &mut res);
        let hop_origin = crate::run_commit::fallback_origin(
            self.provider,
            self.model,
            step.replay_ctx.system_hash.clone(),
            step.replay_ctx.tools_hash.clone(),
        );
        let mut combined = record_hop_segment_and_stitch(
            &mut self.accumulated_res,
            res,
            hop_origin,
            step.store_enabled,
            step.active_continuation_plan.as_ref(),
            utc_now_unix_ms(),
        );
        if !combined.tool_calls.is_empty()
            && combined.dropped_incomplete_tool_calls
            && step.store_enabled
        {
            self.disable_chain_next_step = true;
            combined.store_enabled = false;
        }
        let step_incomplete = classify_incomplete(&combined);
        if self
            .maybe_queue_auto_continuation(step, &mut combined, step_incomplete)
            .await
        {
            self.settle_pending_wallet(pending_wallet);
            return StreamOkOutcome::ContinueLoop;
        }
        self.auto_continue_count = 0;
        self.short_retry_count = 0;
        self.incomplete_reason = step_incomplete;
        let (mut paused_turn, abnormal_stop) =
            self.classify_finish_diagnostics(&combined, step_incomplete);
        let (pending_tool_calls, strip_unexecuted) =
            self.gate_tools_before_commit(&combined, &mut paused_turn);
        let strip_tools = strip_unexecuted || combined.cancelled;
        let run_completion = self.terminal_completion_for_step(
            step,
            &pending_tool_calls,
            paused_turn,
            abnormal_stop,
        );
        let committed_assistant_id = self.commit_reply_if_nonempty(
            Some(step),
            request_id,
            elapsed_ms,
            cost_known,
            &mut combined,
            strip_tools,
            run_completion,
            pending_wallet,
        );
        self.reset_turn_wal();
        StreamOkOutcome::Done(
            committed_assistant_id,
            pending_tool_calls,
            paused_turn,
            abnormal_stop,
        )
    }

    pub(super) fn emit_diagnostic(&self, key: DiagnosticKey, detail_code: Option<String>) {
        emit_logged(
            self.storage,
            self.events_tx,
            Some(self.thread_id.to_owned()),
            EngineEvent::DiagnosticRaised { key, detail_code },
        );
    }

    pub(super) fn fail_step_diagnostic(&mut self, key: DiagnosticKey, detail_code: String) {
        self.failed_key = Some(key.as_key().to_owned());
        self.emit_diagnostic(key, Some(detail_code));
    }

    fn gate_tools_before_commit(
        &mut self,
        combined: &providers::StreamOutcome,
        paused_turn: &mut bool,
    ) -> (Vec<StoredToolCall>, bool) {
        if combined.cancelled {
            *paused_turn = false;
            return (Vec::new(), true);
        }
        let pending = combined.tool_calls.clone();
        if self.max_steps > 0
            && self.step_index >= self.max_steps
            && (!pending.is_empty() || *paused_turn)
        {
            self.fail_step_diagnostic(
                DiagnosticKey::RunStepLimitReached,
                format!("max_steps={}", self.max_steps),
            );
            *paused_turn = false;
            return (Vec::new(), true);
        }
        if !pending.is_empty() {
            let sig = canonical_tool_batch_signature(&pending);
            if detect_tool_cycle(&self.tool_batch_history, &sig) {
                self.fail_step_diagnostic(
                    DiagnosticKey::InternalError,
                    "tool_loop_breaker".to_owned(),
                );
                return (Vec::new(), true);
            }
            record_tool_batch_signature(&mut self.tool_batch_history, sig);
        }
        (pending, false)
    }

    fn record_step_usage_and_spend(
        &mut self,
        step: &mut PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        res: &mut providers::StreamOutcome,
    ) -> (bool, Option<crate::run_commit::PendingWalletSettlement>) {
        self.retry_attempt = 0;
        self.retry_started = None;
        step.extra_reservations.clear();
        crate::turn_context::finalize_step_usage_and_heals(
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
        let rates = step.prov_adv.resolve_rates(
            self.model,
            self.services
                .pricing
                .snapshot()
                .lookup(&self.scope, self.model),
        );
        let cost = providers::estimate_cost_micros(self.provider, rates, &res.usage);
        res.usage.estimated_cost_micros = cost.unwrap_or(MoneyMicros::ZERO);
        self.cancelled = res.cancelled;
        self.total_cost = self
            .total_cost
            .saturating_add(res.usage.estimated_cost_micros);
        self.any_cost_known |= cost.is_some();
        let total_prompt_tokens = if self.provider.dialect == ProviderDialect::Anthropic {
            res.usage
                .input_tokens
                .saturating_add(res.usage.cached_input_tokens)
                .saturating_add(res.usage.cache_creation_input_tokens)
                .saturating_add(res.usage.cache_creation_1h_input_tokens)
        } else {
            res.usage.input_tokens.max(res.usage.cached_input_tokens)
        };
        let ctx_this_turn = if res.usage.initial_input_tokens > 0 {
            res.usage
                .initial_input_tokens
                .saturating_add(res.usage.output_tokens)
                .saturating_add(res.usage.reasoning_tokens)
        } else {
            total_prompt_tokens
        };
        if ctx_this_turn > 0 {
            self.last_ctx_tokens = ctx_this_turn;
        }
        self.cum_in_tokens = self.cum_in_tokens.saturating_add(total_prompt_tokens);
        self.cum_cached_tokens = self
            .cum_cached_tokens
            .saturating_add(res.usage.cached_input_tokens);
        self.cum_out_tokens = self.cum_out_tokens.saturating_add(res.usage.output_tokens);
        let pending_wallet =
            self.build_step_spend_settlement(step, request_id, step_rec_id, elapsed_ms, res);
        (cost.is_some(), pending_wallet)
    }

    fn build_step_spend_settlement(
        &self,
        step: &mut PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        res: &providers::StreamOutcome,
    ) -> Option<crate::run_commit::PendingWalletSettlement> {
        if let Some(id) = step_rec_id {
            let status = if res.cancelled {
                "cancelled"
            } else {
                "completed"
            };
            note_write(
                "run_step_complete",
                self.storage.complete_run_step(
                    id.to_owned(),
                    status.to_owned(),
                    serde_json::json!({
                        "input_tokens": res.usage.input_tokens,
                        "output_tokens": res.usage.output_tokens,
                    })
                    .to_string(),
                    elapsed_ms,
                ),
            );
        }
        let u = &res.usage;
        let has_billed_usage = (u.input_tokens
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
        if has_billed_usage
            || res.dispatched
            || !res.full_text.trim().is_empty()
            || !res.thinking_text.trim().is_empty()
            || !res.tool_calls.is_empty()
            || !res.media.is_empty()
        {
            let settle_status = if res.cancelled {
                "cancelled"
            } else {
                "settled"
            };
            return Some(crate::run_commit::PendingWalletSettlement {
                reservation: step.reservation.take(),
                request_id: request_id.to_owned(),
                usage: res.usage,
                settle_status,
            });
        }
        None
    }

    fn settle_pending_wallet(&self, wallet: Option<crate::run_commit::PendingWalletSettlement>) {
        if let Some(w) = wallet {
            w.settle(
                self.storage,
                self.events_tx,
                self.thread_id,
                &self.provider.id,
                self.model,
            );
        }
    }

    async fn maybe_queue_auto_continuation(
        &mut self,
        step: &PreparedStep,
        combined: &mut providers::StreamOutcome,
        step_incomplete: Option<IncompleteReason>,
    ) -> bool {
        let Some(reason) = step_incomplete else {
            return false;
        };
        let _still_persistent = crate::goal::reconcile_live_persistent_mode(
            self.storage,
            self.events_tx,
            self.thread_id,
            &mut self.persistent_mode,
        );
        if !self.persistent_mode || combined.cancelled {
            return false;
        }
        let plan = plan_continuation(&ContinuationInputs {
            dialect: self.provider.dialect,
            is_openrouter: bistre_protocol::dialect::is_openrouter_base(&self.provider.base_url),
            store_enabled: step.store_enabled,
            background_long_decode: step.prov_adv.background_long_decode,
            acc: combined,
            reason,
            auto_continue_count: self.auto_continue_count,
            max_auto_continuations: MAX_AUTO_CONTINUATIONS,
            short_retry_count: self.short_retry_count,
            remaining_context_tokens: step
                .ctx_window
                .map(|win| win.saturating_sub(step.estimated_input_tokens)),
            can_use_server_chain: step.prov_adv.use_stateful_chaining
                && !self.disable_chain_next_step,
            server_id: combined.provider_response_id.as_deref(),
        });
        if plan.tier == ContinuationTier::Stop {
            return false;
        }
        if step.prov_adv.background_long_decode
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
        self.auto_continue_count = self.auto_continue_count.saturating_add(1);
        self.incomplete_reason = Some(reason);
        self.emit_diagnostic(
            DiagnosticKey::ProviderAutoContinuing,
            Some(format!(
                "{}/{MAX_AUTO_CONTINUATIONS}",
                self.auto_continue_count
            )),
        );
        self.accumulated_res = Some(std::mem::take(combined));
        true
    }

    fn classify_finish_diagnostics(
        &self,
        combined: &providers::StreamOutcome,
        step_incomplete: Option<IncompleteReason>,
    ) -> (bool, bool) {
        if let Some(reason) = step_incomplete {
            self.emit_diagnostic(
                reason.diagnostic_key(),
                reason.detail_code().map(ToOwned::to_owned),
            );
            return (false, true);
        }
        match combined.finish {
            Some(crate::finish::FinishKind::Refusal) => {
                self.emit_diagnostic(DiagnosticKey::ProviderReplyRefused, None);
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
    ) -> Option<String> {
        let manual_src = self.manual_continue_source_id.take();
        if combined.full_text.trim().is_empty()
            && combined.thinking_text.trim().is_empty()
            && combined.tool_calls.is_empty()
            && combined.media.is_empty()
        {
            self.settle_pending_wallet(pending_wallet);
            return None;
        }
        let origin = combined.origin.clone().unwrap_or_else(|| {
            let (sys_hash, tools_hash) = step.map_or_else(
                || (String::new(), String::new()),
                |s| {
                    (
                        s.replay_ctx.system_hash.clone(),
                        s.replay_ctx.tools_hash.clone(),
                    )
                },
            );
            crate::run_commit::fallback_origin(self.provider, self.model, sys_hash, tools_hash)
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
        } else if committed.is_none() && self.failed_key.is_none() {
            self.failed_key = commit_fail;
        }
        committed
    }

    pub(super) fn take_steer_boundary(&mut self) -> Option<bool> {
        let next = (crate::turn_context::RunTurn {
            storage: self.storage,
            events_tx: self.events_tx,
            thread_id: self.thread_id,
            run_id: self.run_id,
            total_cost: self.total_cost,
        })
        .take_steering_in_lane(
            &self.current_parent_id,
            &mut self.step_index,
            Some(bistre_protocol::SteeringLane::Steer),
        )?;
        Some(self.apply_steering_result(next))
    }

    pub(super) fn apply_steering_result(&mut self, next: crate::turn_context::Steering) -> bool {
        match next {
            crate::turn_context::Steering::Continue {
                parent_id,
                stream_node_id,
            } => {
                self.reset_turn_wal();
                self.short_retry_count = 0;
                self.current_parent_id = parent_id;
                self.current_stream_node_id = stream_node_id;
                true
            }
            crate::turn_context::Steering::Done => false,
            crate::turn_context::Steering::Failed(key) => {
                self.failed_key = key;
                false
            }
        }
    }
}
