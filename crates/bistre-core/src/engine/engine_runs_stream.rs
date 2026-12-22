//! Live SSE stream execution, WAL flushing, and transport error recovery for
//! [`super::engine_runs::DurableRun`].

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use bistre_protocol::{
    BistreError, BistreResult, SpendPurpose, TrustPreset, UsageMetrics, lock_or_recover,
};
use bistre_storage::wal_maintenance::{ChunkKind, StagedChunkWrite};

use super::engine_runs::{DurableRun, PreparedStep, StreamErrOutcome};
use crate::continuation::{IncompleteReason, classify_incomplete};
use crate::engine::stream_stitch::HopLeadingEdgeBuffer;
use crate::events::{emit, emit_logged, note_write};
use crate::provider_backoff::ProviderBackoff;
use crate::turn_context::{
    DELTA_FRAME, emit_delta, is_auto_retryable, reserve_paid_request, utc_now_unix_ms,
};
use crate::wallet::SpendReservation;
use crate::{Arc, DiagnosticKey, EngineEvent, compaction, providers};

/// Maximum transport retries per step before abandoning retry backoff.
const MAX_TRANSPORT_RETRIES: u32 = 6;

impl DurableRun<'_> {
    fn build_stream_options<'a>(
        &'a self,
        step: &'a PreparedStep,
        request_id: &'a str,
        transient_shots: &'a [String],
    ) -> providers::StreamRequestOptions<'a> {
        let reply_prefill =
            crate::provider_prefs::load_thread_reply_prefill(self.storage, self.thread_id);
        let cached_caps = crate::capability_cache::active_capabilities(
            self.storage,
            self.provider.dialect,
            &self.provider.base_url,
            self.model,
            utc_now_unix_ms(),
        );
        let tools_enabled = step.tool_catalog.trust_preset != TrustPreset::Off;
        let (continuation_token, previous_server_id) =
            match step.continuation_dispatch.gemini_token() {
                Some((tok, prev_id)) => (
                    Some(tok),
                    prev_id.or_else(|| step.chain.as_ref().map(|c| c.previous_id.as_str())),
                ),
                None => (None, step.chain.as_ref().map(|c| c.previous_id.as_str())),
            };
        providers::StreamRequestOptions {
            replay_ctx: Some(&step.replay_ctx),
            tools_wire: (!step.tools_wire.is_empty()).then_some(step.tools_wire.as_slice()),
            previous_server_id,
            chain_first_new_index: step.chain.as_ref().map_or(0, |c| c.first_new_index),
            store: step.store_enabled,
            private_requests: self.stateless_default,
            allow_insecure_http: step.prov_adv.allow_insecure_http,
            storage: Some(self.storage),
            anthropic_cache_1h: step.prov_adv.anthropic_cache_1h,
            anthropic_server_compaction: step.prov_adv.enable_server_compaction,
            endpoint_path: step.prov_adv.endpoint_path.as_deref(),
            auth_mode: step.prov_adv.auth_mode,
            disable_legacy_fallback: !step.prov_adv.use_legacy_fallback,
            reply_prefill,
            anthropic_beta_headers: Vec::new(),
            extra_headers: step.prov_overrides.headers.clone(),
            extra_body_fields: step.prov_overrides.body_fields.clone(),
            media_out: self.media_out,
            reads: self.reads,
            voice: self
                .media_pick
                .audio
                .voice
                .as_deref()
                .or(self.catalog_voice.as_deref()),
            media_pick: self.media_pick.clone(),
            provider_tools: crate::turn_context::provider_tools_on(
                self.storage,
                self.thread_id,
                &step.prov_adv,
                tools_enabled,
            ),
            paid_tools: crate::paid_tools::paid_tools(
                &step.prov_adv,
                self.provider.dialect,
                self.model_rates.as_ref(),
                tools_enabled,
                crate::turn_context::spending_capped(self.storage, self.thread_id),
            ),
            raw_request_id: Some(request_id),
            transient_images_b64: transient_shots,
            service_tier: step.prov_adv.service_tier,
            background_long_decode: step.prov_adv.background_long_decode,
            model_supports_reasoning: self.model_rates.as_ref().and_then(|r| r.reasoning),
            model_max_output: self.model_rates.as_ref().and_then(|r| r.max_output_tokens),
            cached_caps,
            disable_continuation: false,
            disable_prompt_cache: false,
            flatten_tool_history: step.tools_wire.is_empty() && step.chain.is_none(),
            continuation_token,
        }
    }

    fn queue_wal_batch(&self, batch: Vec<StagedChunkWrite>) {
        if !batch.is_empty()
            && let Err(err) = self.storage.append_agent_run_chunks_queued(batch)
        {
            note_write::<()>("agent_run_chunks", Err(err));
        }
    }

    fn push_stream_chunk(&self, kind: ChunkKind, chunk: &str, dest: &Mutex<String>) {
        let ts_ms = self.run_started.elapsed().as_secs_f64() * 1_000.0;
        let batch = {
            let mut ck = lock_or_recover(&self.wal_ck, "wal_checkpointer");
            let (normalized, batch) = ck.on_chunk(self.run_id, kind, chunk, ts_ms);
            lock_or_recover(dest, "pending_chunk").push_str(normalized.as_ref());
            batch
        };
        self.queue_wal_batch(batch);
    }

    fn flush_stream_frame(&self, pending_delta: &Mutex<String>, pending_thinking: &Mutex<String>) {
        let nid = &self.current_stream_node_id;
        let text = core::mem::take(&mut *lock_or_recover(pending_delta, "pending_delta"));
        emit_delta(self.events_tx, self.thread_id, nid, text);
        let delta = core::mem::take(&mut *lock_or_recover(pending_thinking, "pending_thinking"));
        if !delta.is_empty() {
            emit(
                self.events_tx,
                EngineEvent::ThinkingDelta {
                    thread_id: self.thread_id.to_owned(),
                    node_id: nid.clone(),
                    delta,
                },
            );
        }
        let tick_ms = self.run_started.elapsed().as_secs_f64() * 1_000.0;
        let batch = lock_or_recover(&self.wal_ck, "wal_checkpointer").on_tick(tick_ms);
        self.queue_wal_batch(batch);
    }

    async fn flush_wal_tail(
        &self,
        pending_delta: &Mutex<String>,
        pending_thinking: &Mutex<String>,
    ) {
        let end_ms = self.run_started.elapsed().as_secs_f64() * 1_000.0;
        let final_batch = {
            let mut ck = lock_or_recover(&self.wal_ck, "wal_checkpointer");
            let mut finish_kind = |kind: ChunkKind, dest: &Mutex<String>| {
                let (tail, batch) = ck.finish(self.run_id, kind, end_ms);
                if let Some(t) = tail {
                    lock_or_recover(dest, "pending_chunk").push_str(t);
                }
                batch
            };
            let mut batch = finish_kind(ChunkKind::Text, pending_delta);
            batch.extend(finish_kind(ChunkKind::Thinking, pending_thinking));
            batch
        };
        self.flush_stream_frame(pending_delta, pending_thinking);
        if !final_batch.is_empty() {
            let s = Arc::clone(self.storage);
            let res =
                crate::off_worker::blocking(move || s.append_agent_run_chunks(final_batch)).await;
            note_write("agent_run_chunks", res);
        }
    }

    async fn reserve_gemini_hop_budget(
        &self,
        step: &PreparedStep,
        hop_reservations: &Mutex<Vec<SpendReservation>>,
    ) -> BistreResult<()> {
        if self.is_local {
            return Ok(());
        }
        let (r, _) = reserve_paid_request(
            self.storage,
            self.services,
            self.thread_id,
            self.provider,
            &step.prov_adv,
            self.model,
            crate::turn_context::PromptBudget::Prompt(&step.effective_system_prompt),
            &step.history,
            SpendPurpose::Chat,
        )
        .await?;
        lock_or_recover(hop_reservations, "gemini_hop_reservations").push(r);
        Ok(())
    }

    pub(super) async fn stream_one_llm_call(
        &self,
        step: &mut PreparedStep,
        request_id: &str,
    ) -> (BistreResult<providers::StreamOutcome>, i64) {
        let step_started = Instant::now();
        let pending_delta = Mutex::new(String::new());
        let pending_thinking = Mutex::new(String::new());
        let hop_reservations = Mutex::new(Vec::<SpendReservation>::new());
        let edge_buf = Mutex::new(match (step.hop_is_continuation, &self.accumulated_res) {
            (true, Some(acc)) => HopLeadingEdgeBuffer::for_continuation(&acc.full_text),
            _ => HopLeadingEdgeBuffer::passthrough(),
        });
        let need_thinking_sep = AtomicBool::new(
            step.hop_is_continuation
                && self
                    .accumulated_res
                    .as_ref()
                    .is_some_and(|a| !a.thinking_text.is_empty()),
        );
        let transient_shots = self
            .services
            .host_actions
            .take_transient_screenshots(self.run_id);
        let outcome = if let crate::engine::run_machine::continuation::ContinuationDispatch::Tier0TransportResume {
            ref server_id,
            last_sequence_number,
            ref last_event_id,
        } = step.continuation_dispatch
        {
            self.resume_tier0_transport_stream(
                step,
                server_id,
                last_sequence_number,
                last_event_id.as_deref(),
                &edge_buf,
                &need_thinking_sep,
                &pending_delta,
                &pending_thinking,
            )
            .await
        } else {
            let step_ref: &PreparedStep = step;
            let stream_opts = self.build_stream_options(step_ref, request_id, &transient_shots);
            let stream = providers::stream_completion_with_hop_guard(
                &self.services.http,
                self.provider,
                self.keys,
                self.model,
                &step_ref.effective_system_prompt,
                &step_ref.history,
                step_ref.step_gen_params.clone(),
                Some(&self.services.data_dir),
                &stream_opts,
                self.cancel_flag,
                |chunk| {
                    let emit_text = lock_or_recover(&edge_buf, "hop_edge_buf").push(chunk);
                    if !emit_text.is_empty() {
                        self.push_stream_chunk(ChunkKind::Text, &emit_text, &pending_delta);
                    }
                },
                |chunk| {
                    if !chunk.is_empty() && need_thinking_sep.swap(false, Ordering::SeqCst) {
                        self.push_stream_chunk(ChunkKind::Thinking, "\n\n", &pending_thinking);
                    }
                    self.push_stream_chunk(ChunkKind::Thinking, chunk, &pending_thinking);
                },
                |_usage: UsageMetrics| self.reserve_gemini_hop_budget(step_ref, &hop_reservations),
            );
            tokio::pin!(stream);
            let mut frame = tokio::time::interval(DELTA_FRAME);
            frame.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    out = &mut stream => break out,
                    _ = frame.tick() => self.flush_stream_frame(&pending_delta, &pending_thinking),
                }
            }
        };
        let rem_edge = lock_or_recover(&edge_buf, "hop_edge_buf").finish();
        if !rem_edge.is_empty() {
            self.push_stream_chunk(ChunkKind::Text, &rem_edge, &pending_delta);
        }
        self.flush_wal_tail(&pending_delta, &pending_thinking).await;
        step.extra_reservations
            .extend(lock_or_recover(&hop_reservations, "gemini_hop_reservations").drain(..));
        let elapsed_ms = i64::try_from(step_started.elapsed().as_millis()).unwrap_or(i64::MAX);
        (outcome, elapsed_ms)
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Resumes a Tier 0 server-side SSE stream directly through background_resume."
    )]
    async fn resume_tier0_transport_stream(
        &self,
        step: &PreparedStep,
        server_id: &str,
        last_sequence_number: Option<u64>,
        last_event_id: Option<&str>,
        edge_buf: &Mutex<HopLeadingEdgeBuffer>,
        need_thinking_sep: &AtomicBool,
        pending_delta: &Mutex<String>,
        pending_thinking: &Mutex<String>,
    ) -> BistreResult<providers::StreamOutcome> {
        let mut state = crate::wire_stream::StreamState::default();
        state.out.provider_response_id = Some(server_id.to_owned());
        state.out.last_sequence_number = last_sequence_number;
        state.out.last_event_id = last_event_id.map(ToOwned::to_owned);
        state.out.interrupted = true;
        let bg_ctx = crate::engine::background_resume::BackgroundResumeCtx {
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
        let mut on_delta = |chunk: &str| {
            let emit_text = lock_or_recover(edge_buf, "hop_edge_buf").push(chunk);
            if !emit_text.is_empty() {
                self.push_stream_chunk(ChunkKind::Text, &emit_text, pending_delta);
            }
        };
        let mut on_thinking = |chunk: &str| {
            if !chunk.is_empty() && need_thinking_sep.swap(false, Ordering::SeqCst) {
                self.push_stream_chunk(ChunkKind::Thinking, "\n\n", pending_thinking);
            }
            self.push_stream_chunk(ChunkKind::Thinking, chunk, pending_thinking);
        };
        crate::engine::background_resume::try_resume_background_stream(
            &bg_ctx,
            &mut state,
            &mut on_delta,
            &mut on_thinking,
        )
        .await;
        Ok(state.out)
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
        step.extra_reservations.clear();
        if err.key == DiagnosticKey::ProviderContextOverflow && self.can_compact() {
            return self.handle_overflow_err(step, request_id, step_rec_id, elapsed_ms, err);
        }
        // Transport retry arm precedes `accumulated_res.is_some()` so transient 429/5xx on
        // continuation hops retry without dropping progress or bumping `auto_continue_count`.
        if is_auto_retryable(&err)
            && self.retry_attempt < MAX_TRANSPORT_RETRIES
            && !self.cancel_flag.load(Ordering::SeqCst)
        {
            let scope_key =
                ProviderBackoff::scope_key(&self.provider.id, self.model, self.keys.primary());
            match crate::reactive_wakeup::wait_retry_backoff(
                self.storage,
                self.services,
                self.events_tx,
                self.cancel_flag,
                self.thread_id,
                self.run_id,
                &scope_key,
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
        }
        if let Some(partial) = self.accumulated_res.take() {
            self.commit_partial_on_err(step, request_id, step_rec_id, elapsed_ms, &err, partial);
            return StreamErrOutcome::Stop;
        }
        if !self.cancelled && self.failed_key.is_none() {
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
        }
        StreamErrOutcome::Stop
    }

    fn handle_overflow_err(
        &mut self,
        step: &PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        err: BistreError,
    ) -> StreamErrOutcome {
        self.record_compaction();
        if let Some(mut partial) = self.accumulated_res.take() {
            let manual_src = self.manual_continue_source_id.take();
            partial.interrupted = true;
            if let Some(saved_id) = self.commit_step_reply_if_nonempty(
                step,
                request_id,
                elapsed_ms,
                self.any_cost_known,
                &mut partial,
                manual_src.as_deref(),
                true,
            ) {
                self.current_parent_id = saved_id;
            }
            self.auto_continue_count = 0;
            self.short_retry_count = 0;
            self.incomplete_reason = None;
            self.reset_turn_wal();
        }
        self.complete_error_step(step_rec_id, "retrying", &err, elapsed_ms);
        match compaction::recover_overflow_compaction(
            self.storage,
            self.events_tx,
            self.thread_id,
            &self.current_parent_id,
        ) {
            Ok(Some(summary_id)) => {
                self.current_parent_id = summary_id;
                StreamErrOutcome::RetryLoop
            }
            Ok(None) => {
                self.emit_fatal(err, None);
                StreamErrOutcome::Stop
            }
            Err(read_err) => {
                self.emit_fatal(read_err, None);
                StreamErrOutcome::Stop
            }
        }
    }

    fn commit_partial_on_err(
        &mut self,
        step: &PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        err: &BistreError,
        mut partial: providers::StreamOutcome,
    ) {
        partial.cancelled |= self.cancelled;
        partial.interrupted |= !self.cancelled;
        self.complete_error_step(step_rec_id, "incomplete", err, elapsed_ms);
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
        let manual_src = self.manual_continue_source_id.take();
        drop(self.commit_step_reply_if_nonempty(
            step,
            request_id,
            elapsed_ms,
            self.any_cost_known,
            &mut partial,
            manual_src.as_deref(),
            true,
        ));
        self.reset_turn_wal();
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
