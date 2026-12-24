//! Live SSE stream execution, WAL flushing, and transport error recovery for
//! [`super::engine_runs::DurableRun`].

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use bistre_protocol::{
    BistreError, BistreResult, SpendPurpose, TrustPreset, UsageMetrics, lock_or_recover,
};
use bistre_storage::wal_maintenance::{ChunkKind, StagedChunkWrite, WAL_FLUSH_BYTES_HARD};

use super::engine_runs::{DurableRun, PreparedStep};
use crate::continuation::{IncompleteReason, classify_incomplete};
use crate::engine::run_machine::interpreter::compute_retry_backoff;
use crate::engine::run_machine::{RunEvent, RunMachineState};
use crate::engine::stream_stitch::HopLeadingEdgeBuffer;
use crate::events::{emit, note_write};
use crate::turn_context::{DELTA_FRAME, emit_delta, reserve_paid_request};
use crate::wallet::SpendReservation;
use crate::{Arc, DiagnosticKey, EngineEvent, compaction, providers};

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
            self.services.now_unix_ms(),
        );
        let tools_enabled = step.tool_catalog.trust_preset != TrustPreset::Off;
        let chain_prev = step.chain.as_ref().map(|c| c.previous_id.as_str());
        let (continuation_token, previous_server_id) =
            match step.continuation_dispatch.gemini_token() {
                Some((token, prev)) => (Some(token), prev.or(chain_prev)),
                None => (None, chain_prev),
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
            flatten_tool_history: step.tools_wire.is_empty() && step.chain.is_none(),
            continuation_token,
            ..providers::StreamRequestOptions::default()
        }
    }

    fn queue_wal_batch(&self, batch: Vec<StagedChunkWrite>, ts_ms: f64) {
        if batch.is_empty() {
            return;
        }
        match self.storage.append_agent_run_chunks_queued(batch.clone()) {
            Ok(true) => {}
            Ok(false) => {
                let now = Instant::now();
                let mut last =
                    lock_or_recover(&self.last_wal_backpressure_warn, "wal_backpressure_warn");
                if last.is_none_or(|prev| now.duration_since(prev).as_secs() >= 5) {
                    *last = Some(now);
                    drop(last);
                    tracing::warn!(
                        run_id = self.run_id,
                        chunks = batch.len(),
                        "sqlite writer queue full; re-staging streaming WAL batch"
                    );
                }
                let hard_batch = {
                    let mut ck = lock_or_recover(&self.wal_ck, "wal_checkpointer");
                    ck.restage_batch(batch, ts_ms);
                    if ck.total_unsaved_bytes() >= WAL_FLUSH_BYTES_HARD {
                        ck.drain_all(ts_ms)
                    } else {
                        Vec::new()
                    }
                };
                if !hard_batch.is_empty() {
                    note_write(
                        "agent_run_chunks_blocking_fallback",
                        self.storage.append_agent_run_chunks(hard_batch),
                    );
                }
            }
            Err(err) => {
                note_write::<()>("agent_run_chunks", Err(err));
            }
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
        self.queue_wal_batch(batch, ts_ms);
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
        self.queue_wal_batch(batch, tick_ms);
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
        let on_text = |chunk: &str| {
            let emit_text = lock_or_recover(&edge_buf, "hop_edge_buf").push(chunk);
            if !emit_text.is_empty() {
                self.push_stream_chunk(ChunkKind::Text, &emit_text, &pending_delta);
            }
        };
        let on_thinking = |chunk: &str| {
            if !chunk.is_empty() && need_thinking_sep.swap(false, Ordering::SeqCst) {
                self.push_stream_chunk(ChunkKind::Thinking, "\n\n", &pending_thinking);
            }
            self.push_stream_chunk(ChunkKind::Thinking, chunk, &pending_thinking);
        };
        let outcome = if let Some(transport) = &self.services.stream_transport {
            crate::run_machine::replay::stream_durable_step(
                transport.as_ref(),
                (self.run_id, self.thread_id, request_id),
                (self.provider, self.model),
                step,
                (&on_text, &on_thinking),
            )
            .await
        } else if let Some(resumed) =
            crate::engine::run_machine::continuation::try_resume_tier0_dispatch(
                &step.continuation_dispatch,
                &self.services.http,
                self.provider,
                self.keys,
                &step.prov_adv,
                &step.step_gen_params.reasoning_effort,
                self.cancel_flag,
                on_text,
                on_thinking,
            )
            .await
        {
            resumed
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
                on_text,
                on_thinking,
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

    pub(super) fn handle_stream_err(
        &mut self,
        state: &RunMachineState,
        step: &mut PreparedStep,
        (request_id, step_rec_id, elapsed_ms): (&str, Option<&str>, i64),
        err: BistreError,
    ) -> RunEvent {
        drop(step.reservation.take());
        step.extra_reservations.clear();
        if err.key == DiagnosticKey::ProviderContextOverflow && self.can_compact(state.step_index) {
            return self.handle_overflow_err(
                state,
                step,
                (request_id, step_rec_id, elapsed_ms),
                err,
            );
        }
        // Transport retry arm precedes `accumulated_res.is_some()` so transient 429/5xx on
        // continuation hops retry without dropping progress or bumping `auto_continue_count`.
        if !self.cancel_flag.load(Ordering::SeqCst)
            && let Some(wait_ms) = compute_retry_backoff(
                &err,
                state.retry_attempt,
                state.config.max_transport_retries,
                &mut self.retry_started,
                self.run_id,
            )
        {
            self.complete_error_step(step_rec_id, "retrying", &err, elapsed_ms, Some(wait_ms));
            self.pending_retry_err = Some(err.clone());
            return RunEvent::stream_failed(err.key, err.detail_code, Some(wait_ms));
        }
        if let Some(partial) = self.accumulated_res.take() {
            let reason = self.commit_partial_on_err(
                state,
                step,
                request_id,
                step_rec_id,
                elapsed_ms,
                &err,
                partial,
            );
            return RunEvent::StreamInterruptedPartial { reason };
        }
        self.complete_error_step(step_rec_id, "failed", &err, elapsed_ms, None);
        RunEvent::stream_failed(err.key, err.detail_code, None)
    }

    fn handle_overflow_err(
        &mut self,
        state: &RunMachineState,
        step: &PreparedStep,
        (request_id, step_rec_id, elapsed_ms): (&str, Option<&str>, i64),
        err: BistreError,
    ) -> RunEvent {
        self.record_compaction(state.step_index);
        if let Some(mut partial) = self.accumulated_res.take() {
            partial.interrupted = true;
            if let (Some(id), _) = self.commit_reply_if_nonempty(
                Some(step),
                request_id,
                elapsed_ms,
                self.any_cost_known,
                &mut partial,
                true,
                None,
                None,
            ) {
                self.current_parent_id = id;
            }
            self.reset_turn_wal();
        }
        self.complete_error_step(step_rec_id, "retrying", &err, elapsed_ms, None);
        match compaction::recover_overflow_compaction(
            self.storage,
            self.events_tx,
            self.thread_id,
            &self.current_parent_id,
        ) {
            Ok(Some(summary_id)) => {
                self.current_parent_id = summary_id;
                RunEvent::ContextCompacted
            }
            Ok(None) => RunEvent::stream_failed(err.key, err.detail_code, None),
            Err(read_err) => RunEvent::stream_failed(read_err.key, read_err.detail_code, None),
        }
    }

    #[expect(
        clippy::too_many_arguments,
        reason = "Commits partial continuation outcome atomically on stream error."
    )]
    fn commit_partial_on_err(
        &mut self,
        state: &RunMachineState,
        step: &PreparedStep,
        request_id: &str,
        step_rec_id: Option<&str>,
        elapsed_ms: i64,
        err: &BistreError,
        mut partial: providers::StreamOutcome,
    ) -> IncompleteReason {
        partial.cancelled |= state.cancelled;
        partial.interrupted |= !state.cancelled;
        self.complete_error_step(step_rec_id, "incomplete", err, elapsed_ms, None);
        let reason = state
            .incomplete_reason
            .or_else(|| classify_incomplete(&partial))
            .unwrap_or(IncompleteReason::StreamInterrupted);
        self.emit_diagnostic_logged(
            reason.diagnostic_key(),
            reason.detail_code().map(ToOwned::to_owned),
        );
        let completion =
            Self::current_atomic_completion(state, false, Some(reason), crate::MoneyMicros::ZERO);
        drop(self.commit_reply_if_nonempty(
            Some(step),
            request_id,
            elapsed_ms,
            self.any_cost_known,
            &mut partial,
            true,
            Some(completion),
            None,
        ));
        self.reset_turn_wal();
        reason
    }

    fn complete_error_step(
        &self,
        id: Option<&str>,
        status: &str,
        err: &BistreError,
        ms: i64,
        retry_ms: Option<u64>,
    ) {
        if let Some(id) = id {
            let out = match retry_ms {
                Some(w) => serde_json::json!({ "error": err.key.as_key(), "retry_in_ms": w }),
                None => serde_json::json!({ "error": err.key.as_key() }),
            };
            note_write(
                "run_step_complete",
                self.storage.complete_run_step(
                    id.to_owned(),
                    status.to_owned(),
                    out.to_string(),
                    ms,
                ),
            );
        }
    }
}
