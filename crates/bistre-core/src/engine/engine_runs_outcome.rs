//! Stream success and error handling helpers for [`super::engine_runs::DurableRun`].

use bistre_protocol::BistreError;

use super::engine_runs::{DurableRun, PreparedStep, StreamErrOutcome, StreamOkOutcome};
use crate::continuation::{
    IncompleteReason, MAX_AUTO_CONTINUATIONS, classify_incomplete, stitch_outcome,
};
use crate::events::{emit_logged, note_write};
use crate::replay_policy::TurnOriginMeta;
use crate::turn_context::is_auto_retryable;
use crate::{DiagnosticKey, EngineEvent, MoneyMicros, Ordering, compaction, providers};

impl DurableRun<'_> {
    pub(super) fn handle_stream_ok(
        &mut self,
        step: &mut PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        mut res: providers::StreamOutcome,
    ) -> StreamOkOutcome {
        let cost_known =
            self.record_step_usage_and_spend(step, request_id, step_rec_id, elapsed_ms, &mut res);
        let mut combined = match self.accumulated_res.take() {
            Some(mut acc) => {
                stitch_outcome(&mut acc, res);
                acc
            }
            None => res,
        };
        if combined.interrupted {
            combined.tool_calls.clear();
        }
        let pending_tool_calls = combined.tool_calls.clone();
        let step_incomplete = classify_incomplete(&combined);
        if self.maybe_queue_auto_continuation(&mut combined, step_incomplete) {
            return StreamOkOutcome::ContinueLoop;
        }
        self.auto_continue_count = 0;
        self.consecutive_thinking_only = 0;
        self.incomplete_reason = step_incomplete;
        let (paused_turn, abnormal_stop) =
            self.classify_finish_diagnostics(&combined, step_incomplete);
        let committed_assistant_id = self.commit_step_reply_if_nonempty(
            step,
            request_id,
            elapsed_ms,
            cost_known,
            &mut combined,
        );
        StreamOkOutcome::Done {
            committed_assistant_id,
            pending_tool_calls,
            paused_turn,
            abnormal_stop,
        }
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
        let ctx_this_turn = if res.usage.initial_input_tokens > 0 {
            res.usage
                .initial_input_tokens
                .saturating_add(res.usage.output_tokens)
                .saturating_add(res.usage.reasoning_tokens)
        } else {
            res.usage
                .input_tokens
                .saturating_add(res.usage.cached_input_tokens)
                .saturating_add(res.usage.cache_creation_input_tokens)
        };
        if ctx_this_turn > 0 {
            self.last_ctx_tokens = ctx_this_turn;
        }
        self.cum_in_tokens = self.cum_in_tokens.saturating_add(res.usage.input_tokens);
        self.cum_cached_tokens = self
            .cum_cached_tokens
            .saturating_add(res.usage.cached_input_tokens);
        self.cum_out_tokens = self.cum_out_tokens.saturating_add(res.usage.output_tokens);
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
            || res.usage.cache_creation_input_tokens > 0;
        if has_billed_usage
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
        cost.is_some()
    }

    fn maybe_queue_auto_continuation(
        &mut self,
        combined: &mut providers::StreamOutcome,
        step_incomplete: Option<IncompleteReason>,
    ) -> bool {
        let Some(reason) = step_incomplete else {
            return false;
        };
        if !self.persistent_mode
            || combined.cancelled
            || self.auto_continue_count >= MAX_AUTO_CONTINUATIONS
        {
            return false;
        }
        self.auto_continue_count = self.auto_continue_count.saturating_add(1);
        self.consecutive_thinking_only = if reason == IncompleteReason::ThinkingOnlyStop {
            self.consecutive_thinking_only.saturating_add(1)
        } else {
            0
        };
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

    fn commit_step_reply_if_nonempty(
        &mut self,
        step: &PreparedStep,
        request_id: &str,
        elapsed_ms: i64,
        cost_known: bool,
        combined: &mut providers::StreamOutcome,
    ) -> Option<String> {
        if combined.full_text.trim().is_empty()
            && combined.thinking_text.trim().is_empty()
            && combined.tool_calls.is_empty()
            && combined.media.is_empty()
        {
            return None;
        }
        let origin = TurnOriginMeta {
            dialect: self.provider.dialect,
            provider_id: self.provider.id.clone(),
            model_id: self.model.to_owned(),
            system_hash: step.replay_ctx.system_hash.clone(),
            tools_hash: step.replay_ctx.tools_hash.clone(),
        };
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
                store_enabled: step.store_enabled,
                elapsed_ms,
                cost_known,
            },
            combined,
            &mut self.failed_key,
        )
    }

    pub(super) async fn handle_stream_err(
        &mut self,
        step: &mut PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        err: BistreError,
    ) -> StreamErrOutcome {
        drop(step.reservation.take());
        if err.key == DiagnosticKey::ProviderContextOverflow && !self.overflow_compacted {
            self.overflow_compacted = true;
            self.complete_error_step(step_rec_id, "retrying", &err, elapsed_ms);
            match compaction::recover_overflow_compaction(
                self.storage,
                self.events_tx,
                self.thread_id,
                &self.current_parent_id,
            ) {
                Ok(Some(summary_id)) => {
                    self.current_parent_id = summary_id;
                    return StreamErrOutcome::RetryLoop;
                }
                Ok(None) => self.emit_fatal(err, None),
                Err(read_err) => self.emit_fatal(read_err, None),
            }
            return StreamErrOutcome::Stop;
        }
        if let Some(mut partial) = self.accumulated_res.take() {
            self.complete_error_step(step_rec_id, "incomplete", &err, elapsed_ms);
            let reason = self
                .incomplete_reason
                .or_else(|| classify_incomplete(&partial))
                .unwrap_or(IncompleteReason::StreamInterrupted);
            self.incomplete_reason = Some(reason);
            emit_logged(
                self.storage,
                self.events_tx,
                Some(self.thread_id.to_owned()),
                EngineEvent::DiagnosticRaised {
                    key: reason.diagnostic_key(),
                    detail_code: reason.detail_code().map(ToOwned::to_owned),
                },
            );
            let origin = TurnOriginMeta {
                dialect: self.provider.dialect,
                provider_id: self.provider.id.clone(),
                model_id: self.model.to_owned(),
                system_hash: step.replay_ctx.system_hash.clone(),
                tools_hash: step.replay_ctx.tools_hash.clone(),
            };
            drop(crate::run_commit::commit_assistant_reply(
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
                    store_enabled: step.store_enabled,
                    elapsed_ms,
                    cost_known: self.any_cost_known,
                },
                &mut partial,
                &mut self.failed_key,
            ));
            return StreamErrOutcome::Stop;
        }
        if is_auto_retryable(&err) && !self.cancel_flag.load(Ordering::SeqCst) {
            match crate::reactive_wakeup::wait_retry_backoff(
                self.storage,
                self.services,
                self.events_tx,
                self.cancel_flag,
                self.thread_id,
                self.run_id,
                &self.provider.id,
                step_rec_id,
                elapsed_ms,
                &err,
                &mut self.retry_attempt,
                &mut self.retry_started,
            )
            .await
            {
                crate::reactive_wakeup::RetryWaitOutcome::Retry => {
                    return StreamErrOutcome::RetryLoop;
                }
                crate::reactive_wakeup::RetryWaitOutcome::BudgetExhausted => {
                    self.failed_key = Some(err.key.as_key().to_owned());
                }
                crate::reactive_wakeup::RetryWaitOutcome::Cancelled => self.cancelled = true,
            }
            return StreamErrOutcome::Stop;
        }
        self.failed_key = Some(err.key.as_key().to_owned());
        self.complete_error_step(step_rec_id, "failed", &err, elapsed_ms);
        emit_logged(
            self.storage,
            self.events_tx,
            Some(self.thread_id.to_owned()),
            EngineEvent::DiagnosticRaised {
                key: err.key,
                detail_code: err.detail_code,
            },
        );
        StreamErrOutcome::Stop
    }

    fn complete_error_step(
        &self,
        step_rec_id: Option<&str>,
        status: &str,
        err: &BistreError,
        elapsed_ms: i64,
    ) {
        if let Some(id) = step_rec_id {
            note_write(
                "run_step_complete",
                self.storage.complete_run_step(
                    id.to_owned(),
                    status.to_owned(),
                    serde_json::json!({ "error": err.key.as_key() }).to_string(),
                    elapsed_ms,
                ),
            );
        }
    }
}
