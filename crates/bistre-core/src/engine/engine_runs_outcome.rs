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
use crate::replay_policy::{StoredToolCall, TurnOriginMeta};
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
        let cost_known =
            self.record_step_usage_and_spend(step, request_id, step_rec_id, elapsed_ms, &mut res);
        let hop_origin = TurnOriginMeta {
            dialect: self.provider.dialect,
            provider_id: self.provider.id.clone(),
            model_id: self.model.to_owned(),
            system_hash: step.replay_ctx.system_hash.clone(),
            tools_hash: step.replay_ctx.tools_hash.clone(),
        };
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
            return StreamOkOutcome::ContinueLoop;
        }
        self.auto_continue_count = 0;
        self.short_retry_count = 0;
        self.incomplete_reason = step_incomplete;
        let (mut paused_turn, abnormal_stop) =
            self.classify_finish_diagnostics(&combined, step_incomplete);
        let (pending_tool_calls, strip_unexecuted) =
            self.gate_tools_before_commit(&combined, &mut paused_turn);
        let manual_src = self.manual_continue_source_id.take();
        let strip_tools = strip_unexecuted || combined.cancelled;
        let committed_assistant_id = self.commit_step_reply_if_nonempty(
            step,
            request_id,
            elapsed_ms,
            cost_known,
            &mut combined,
            manual_src.as_deref(),
            strip_tools,
        );
        self.reset_turn_wal();
        StreamOkOutcome::Done {
            committed_assistant_id,
            pending_tool_calls,
            paused_turn,
            abnormal_stop,
        }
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
            self.failed_key = Some(DiagnosticKey::RunStepLimitReached.as_key().to_owned());
            emit_logged(
                self.storage,
                self.events_tx,
                Some(self.thread_id.to_owned()),
                EngineEvent::DiagnosticRaised {
                    key: DiagnosticKey::RunStepLimitReached,
                    detail_code: Some(format!("max_steps={}", self.max_steps)),
                },
            );
            *paused_turn = false;
            return (Vec::new(), true);
        }
        if !pending.is_empty() {
            let sig = canonical_tool_batch_signature(&pending);
            if detect_tool_cycle(&self.tool_batch_history, &sig) {
                self.failed_key = Some(DiagnosticKey::InternalError.as_key().to_owned());
                emit_logged(
                    self.storage,
                    self.events_tx,
                    Some(self.thread_id.to_owned()),
                    EngineEvent::DiagnosticRaised {
                        key: DiagnosticKey::InternalError,
                        detail_code: Some("tool_loop_breaker".to_owned()),
                    },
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
    ) -> bool {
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
        self.settle_step_spend_if_billable(step, request_id, step_rec_id, elapsed_ms, res);
        cost.is_some()
    }

    fn settle_step_spend_if_billable(
        &self,
        step: &mut PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        res: &providers::StreamOutcome,
    ) {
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
        let has_billed_usage = res.usage.input_tokens > 0
            || res.usage.output_tokens > 0
            || res.usage.reasoning_tokens > 0
            || res.usage.cached_input_tokens > 0
            || res.usage.cache_creation_input_tokens > 0
            || res.usage.cache_creation_1h_input_tokens > 0
            || res.usage.output_image_tokens > 0
            || res.usage.output_audio_tokens > 0
            || res.usage.web_searches > 0
            || res.usage.code_sessions > 0;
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
            crate::run_commit::settle_chat_spend(
                self.storage,
                self.events_tx,
                step.reservation.take(),
                self.thread_id,
                &self.provider.id,
                self.model,
                request_id,
                &res.usage,
                settle_status,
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
        emit_logged(
            self.storage,
            self.events_tx,
            Some(self.thread_id.to_owned()),
            EngineEvent::DiagnosticRaised {
                key: DiagnosticKey::ProviderAutoContinuing,
                detail_code: Some(format!(
                    "{}/{MAX_AUTO_CONTINUATIONS}",
                    self.auto_continue_count
                )),
            },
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
            emit_logged(
                self.storage,
                self.events_tx,
                Some(self.thread_id.to_owned()),
                EngineEvent::DiagnosticRaised {
                    key: reason.diagnostic_key(),
                    detail_code: reason.detail_code().map(ToOwned::to_owned),
                },
            );
            return (false, true);
        }
        match combined.finish {
            Some(crate::finish::FinishKind::Refusal) => {
                emit_logged(
                    self.storage,
                    self.events_tx,
                    Some(self.thread_id.to_owned()),
                    EngineEvent::DiagnosticRaised {
                        key: DiagnosticKey::ProviderReplyRefused,
                        detail_code: None,
                    },
                );
                (false, true)
            }
            Some(crate::finish::FinishKind::PauseTurn) => (true, false),
            _ => (false, false),
        }
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Explicit commit metadata avoids cloning PreparedStep."
    )]
    pub(super) fn commit_step_reply_if_nonempty(
        &mut self,
        step: &PreparedStep,
        request_id: &str,
        elapsed_ms: i64,
        cost_known: bool,
        combined: &mut providers::StreamOutcome,
        manual_continue_source_id: Option<&str>,
        strip_unexecuted_tools: bool,
    ) -> Option<String> {
        if combined.full_text.trim().is_empty()
            && combined.thinking_text.trim().is_empty()
            && combined.tool_calls.is_empty()
            && combined.media.is_empty()
        {
            return None;
        }
        let origin = combined.origin.clone().unwrap_or_else(|| TurnOriginMeta {
            dialect: self.provider.dialect,
            provider_id: self.provider.id.clone(),
            model_id: self.model.to_owned(),
            system_hash: step.replay_ctx.system_hash.clone(),
            tools_hash: step.replay_ctx.tools_hash.clone(),
        });
        let store_enabled = combined.store_enabled;
        crate::run_commit::commit_assistant_reply(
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
                manual_continue_source_id,
                strip_unexecuted_tools,
            },
            combined,
            &mut self.failed_key,
        )
    }
}

pub(super) struct RunWire {
    pub(super) wired: bistre_protocol::ProviderProfile,
    pub(super) scope: crate::registry::CatalogScope,
    pub(super) model_rates: Option<crate::registry::ModelRates>,
    pub(super) media_out: crate::registry::ModalitySet,
    pub(super) reads: Option<crate::registry::ModalitySet>,
    pub(super) catalog_voice: Option<String>,
    pub(super) accumulated_res: Option<providers::StreamOutcome>,
    pub(super) manual_continue_source_id: Option<String>,
    pub(super) incomplete_reason: Option<IncompleteReason>,
}

pub(super) async fn resolve_run_wire(
    storage: &crate::Arc<crate::StorageHandle>,
    services: &crate::turn_context::StreamServices,
    provider: &bistre_protocol::ProviderProfile,
    model: &str,
    continuation_seed: Option<crate::continuation::ContinuationSeed>,
) -> RunWire {
    let adv = crate::provider_prefs::load_provider_advanced(storage, &provider.id);
    let wired = adv.speaking(provider);
    let scope = crate::registry::CatalogScope::of(&wired);
    let raw_rates = services.pricing.rates_for(&scope, model).await;
    let model_rates = adv.resolve_rates(model, raw_rates);
    let wired = crate::media_gen::chat_wire_for(wired, model_rates.as_ref());
    let (accumulated_res, manual_continue_source_id, incomplete_reason) = continuation_seed
        .map(crate::engine::continuation_plan::stream_outcome_from_seed)
        .map_or((None, None, None), |(o, s, r)| (Some(o), Some(s), Some(r)));
    RunWire {
        wired,
        scope,
        media_out: adv
            .output_modalities(model, model_rates.clone())
            .unwrap_or_default(),
        reads: model_rates.as_ref().and_then(|r| r.input_modalities),
        model_rates,
        catalog_voice: services
            .pricing
            .snapshot()
            .voice(model)
            .map(ToOwned::to_owned),
        accumulated_res,
        manual_continue_source_id,
        incomplete_reason,
    }
}
