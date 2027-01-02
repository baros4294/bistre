//! Live SSE stream execution, WAL flushing, and transport error recovery for
//! [`super::engine_runs::DurableRun`].

use std::sync::Mutex;
use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Instant;

use bistre_protocol::{BistreError, BistreResult, TrustPreset, lock_or_recover};
use bistre_storage::wal_maintenance::{ChunkKind, StagedChunkWrite, WAL_FLUSH_BYTES_HARD};

use super::engine_runs::{DurableRun, PreparedStep};
use super::engine_runs_outcome::{ReplyCommitCtx, commit_reply_if_nonempty_sync};
use crate::engine::crash_resume::classify_incomplete;
use crate::engine::run_machine::interpreter::compute_retry_backoff;
use crate::engine::run_machine::{RunEvent, RunMachineState};
use crate::engine::stream_stitch::HopLeadingEdgeBuffer;
use crate::events::{emit, emit_diag_logged, note_write};
use crate::turn_context::{DELTA_FRAME, emit_delta};
use crate::wallet::SpendReservation;
use crate::{Arc, EngineEvent, providers};
use bistre_protocol::run_machine::IncompleteReason;

#[cfg(feature = "desktop-host")]
type SpeculativeSlot = Option<crate::agent::tool_prefetch::SpeculativePrefetcher>;
#[cfg(not(feature = "desktop-host"))]
type SpeculativeSlot = ();

impl DurableRun<'_> {
    pub(super) fn build_stream_options<'a>(
        &'a self,
        step: &'a PreparedStep,
        request_id: &'a str,
        transient_shots: &'a [String],
    ) -> providers::StreamRequestOptions<'a> {
        let tools_enabled = step.tool_catalog.trust_preset != TrustPreset::Off;
        let previous_server_id = step.chain.as_ref().map(|c| c.previous_id.as_str());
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
            reply_prefill: step.stream_prefs.reply_prefill.clone(),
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
            provider_tools: step.stream_prefs.provider_tools,
            paid_tools: crate::paid_tools::paid_tools(
                &step.prov_adv,
                self.provider.dialect,
                self.model_rates.as_ref(),
                tools_enabled,
                step.stream_prefs.spending_capped,
            ),
            raw_request_id: Some(request_id),
            transient_images_b64: transient_shots,
            service_tier: step.prov_adv.service_tier,
            background_long_decode: step.prov_adv.background_long_decode,
            model_supports_reasoning: self.model_rates.as_ref().and_then(|r| r.reasoning),
            model_max_output: self.model_rates.as_ref().and_then(|r| r.max_output_tokens),
            cached_caps: step.stream_prefs.cached_caps.clone(),
            flatten_tool_history: step.tools_wire.is_empty() && step.chain.is_none(),
            #[cfg(any(test, feature = "replay-harness"))]
            replay_recorder: self.services.replay_recorder.clone(),
            ..providers::StreamRequestOptions::default()
        }
    }

    fn queue_wal_batch(&self, batch: Vec<StagedChunkWrite>, ts_ms: f64) {
        if batch.is_empty() {
            return;
        }
        match self.storage.append_agent_run_chunks_queued(batch) {
            Ok(None) => {}
            Ok(Some(batch)) => {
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
                    if ck.total_unsaved_bytes() >= WAL_FLUSH_BYTES_HARD
                        && self
                            .wal_fallback_in_flight
                            .compare_exchange(false, true, Ordering::AcqRel, Ordering::Acquire)
                            .is_ok()
                    {
                        let drained = ck.drain_all(ts_ms);
                        if drained.is_empty() {
                            self.wal_fallback_in_flight.store(false, Ordering::Release);
                        }
                        drained
                    } else {
                        Vec::new()
                    }
                };
                if !hard_batch.is_empty() {
                    let storage = Arc::clone(self.storage);
                    let in_flight = Arc::clone(&self.wal_fallback_in_flight);
                    let run_flush = move || {
                        struct ResetGuard(Arc<AtomicBool>);
                        impl Drop for ResetGuard {
                            fn drop(&mut self) {
                                self.0.store(false, Ordering::Release);
                            }
                        }
                        let _reset = ResetGuard(in_flight);
                        note_write(
                            "agent_run_chunks_blocking_fallback",
                            storage.append_agent_run_chunks(hard_batch),
                        );
                    };
                    if tokio::runtime::Handle::try_current().is_ok() {
                        drop(crate::task_spawn::spawn_blocking_erased(run_flush));
                    } else {
                        run_flush();
                    }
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

    async fn drive_stream_with_flushes<Fut>(
        &self,
        stream: Fut,
        pending_delta: &Mutex<String>,
        pending_thinking: &Mutex<String>,
    ) -> BistreResult<providers::StreamOutcome>
    where
        Fut: Future<Output = BistreResult<providers::StreamOutcome>>,
    {
        tokio::pin!(stream);
        let mut frame = tokio::time::interval(DELTA_FRAME);
        frame.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
        loop {
            tokio::select! {
                out = &mut stream => break out,
                _ = frame.tick() => self.flush_stream_frame(pending_delta, pending_thinking),
            }
        }
    }

    pub(super) async fn stream_one_llm_call(
        &self,
        step: &mut PreparedStep,
        request_id: &str,
    ) -> (BistreResult<providers::StreamOutcome>, i64, SpeculativeSlot) {
        let step_started = Instant::now();
        let pending_delta = Mutex::new(String::new());
        let pending_thinking = Mutex::new(String::new());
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
            .peek_transient_screenshots(self.run_id);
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
        #[cfg(feature = "desktop-host")]
        let mut speculative = if !step.hop_is_continuation && !step.tools_wire.is_empty() {
            crate::agent::tool_prefetch::SpeculativePrefetcher::try_prepare(
                self.storage,
                self.services,
                &step.tool_catalog,
                self.stop_signal,
                self.thread_id,
                self.run_id,
                &self.run_policy,
            )
            .await
        } else {
            None
        };
        #[cfg(not(feature = "desktop-host"))]
        let speculative = ();
        #[cfg(any(test, feature = "replay-harness"))]
        let replay_outcome = if let Some(transport) = &self.services.stream_transport {
            let stream = crate::run_machine::replay::stream_durable_step(
                transport.as_ref(),
                (self.run_id, self.thread_id, request_id),
                (self.provider, self.model),
                step,
                on_text,
                on_thinking,
            );
            Some(
                self.drive_stream_with_flushes(stream, &pending_delta, &pending_thinking)
                    .await,
            )
        } else {
            None
        };
        #[cfg(not(any(test, feature = "replay-harness")))]
        let replay_outcome: Option<BistreResult<crate::wire_stream::StreamOutcome>> = None;
        let outcome = if let Some(outcome) = replay_outcome {
            outcome
        } else {
            let step_ref: &PreparedStep = step;
            let stream_opts = self.build_stream_options(step_ref, request_id, &transient_shots);
            let req = providers::StreamCompletionRequest {
                client: &self.services.http,
                provider: self.provider,
                keys: self.keys,
                model: self.model,
                system_prompt: &step_ref.effective_system_prompt,
                history: &step_ref.history,
                gen_params: step_ref.step_gen_params.clone(),
                data_dir: Some(&self.services.data_dir),
                options: &stream_opts,
                cancel_flag: self.stop_signal,
            };
            #[cfg(feature = "desktop-host")]
            let stream = providers::stream_completion_with_tool_hook(
                req,
                on_text,
                on_thinking,
                |idx, call| {
                    if let Some(sp) = speculative.as_mut() {
                        sp.on_tool_call(idx, call);
                    }
                },
            );
            #[cfg(not(feature = "desktop-host"))]
            let stream = providers::stream_completion(req, on_text, on_thinking);
            self.drive_stream_with_flushes(stream, &pending_delta, &pending_thinking)
                .await
        };
        let rem_edge = lock_or_recover(&edge_buf, "hop_edge_buf").finish();
        if !rem_edge.is_empty() {
            self.push_stream_chunk(ChunkKind::Text, &rem_edge, &pending_delta);
        }
        self.flush_wal_tail(&pending_delta, &pending_thinking).await;
        let elapsed_ms = i64::try_from(step_started.elapsed().as_millis()).unwrap_or(i64::MAX);
        (outcome, elapsed_ms, speculative)
    }

    pub(super) async fn handle_stream_err(
        &mut self,
        state: &RunMachineState,
        step: &mut PreparedStep,
        (request_id, step_rec_id, elapsed_ms): (&str, Option<&str>, i64),
        err: BistreError,
    ) -> RunEvent {
        let try_overflow = !self.stop_signal.is_stopped()
            && err.key == bistre_protocol::DiagnosticKey::ProviderContextOverflow
            && self.overflow_compacted_step != Some(state.step_index);
        if try_overflow {
            self.overflow_compacted_step = Some(state.step_index);
        }
        let retry_budget = (!self.stop_signal.is_stopped())
            .then_some((state.retry_attempt, state.config.max_transport_retries));
        let job = StreamErrJob {
            commit: self.reply_commit_ctx(Some(step), request_id, elapsed_ms),
            step_rec_id: step_rec_id.map(str::to_owned),
            reservation: step.reservation.take(),
            try_overflow,
            retry_budget,
            retry_started: self.retry_started,
            state_cancelled: state.cancelled,
            state_incomplete_reason: state.incomplete_reason,
            any_cost_known: self.any_cost_known,
            accumulated_res: self.accumulated_res.take(),
            err,
        };
        let joined = crate::off_worker::blocking(move || Ok(complete_stream_err_sync(job))).await;
        match joined {
            Ok(StreamErrOutcome::OverflowCompacted { committed_head }) => {
                committed_head
                    .to_hex()
                    .as_str()
                    .clone_into(&mut self.current_parent_id);
                self.disable_chain_next_step = true;
                self.accumulated_res = None;
                self.reset_turn_wal();
                RunEvent::ContextCompacted
            }
            Ok(StreamErrOutcome::Retry {
                wait_ms,
                retry_started,
                accumulated_res,
                err,
            }) => {
                self.retry_started = retry_started;
                self.accumulated_res = accumulated_res.map(|res| *res);
                self.pending_retry_err = Some(err.clone());
                RunEvent::stream_failed(err.key, err.detail_code, Some(wait_ms))
            }
            Ok(StreamErrOutcome::PartialCommitted {
                reason,
                retry_started,
            }) => {
                self.retry_started = retry_started;
                self.resume_paused = false;
                self.reset_turn_wal();
                RunEvent::StreamInterruptedPartial { reason }
            }
            Ok(StreamErrOutcome::Failed { retry_started, err }) => {
                self.retry_started = retry_started;
                self.resume_paused = false;
                RunEvent::stream_failed(err.key, err.detail_code, None)
            }
            Err(join_err) => {
                let (key, detail) = (join_err.key, join_err.detail_code.clone());
                note_write::<()>("handle_stream_err", Err(join_err));
                self.resume_paused = false;
                RunEvent::stream_failed(key, detail, None)
            }
        }
    }
}

struct StreamErrJob {
    commit: ReplyCommitCtx,
    step_rec_id: Option<String>,
    reservation: Option<SpendReservation>,
    try_overflow: bool,
    retry_budget: Option<(u32, u32)>,
    retry_started: Option<Instant>,
    state_cancelled: bool,
    state_incomplete_reason: Option<IncompleteReason>,
    any_cost_known: bool,
    accumulated_res: Option<providers::StreamOutcome>,
    err: BistreError,
}

enum StreamErrOutcome {
    OverflowCompacted {
        committed_head: bistre_protocol::NodeId,
    },
    Retry {
        wait_ms: u64,
        retry_started: Option<Instant>,
        accumulated_res: Option<Box<providers::StreamOutcome>>,
        err: BistreError,
    },
    PartialCommitted {
        reason: IncompleteReason,
        retry_started: Option<Instant>,
    },
    Failed {
        retry_started: Option<Instant>,
        err: BistreError,
    },
}

fn complete_stream_err_sync(mut job: StreamErrJob) -> StreamErrOutcome {
    drop(job.reservation.take());
    let step_id = job.step_rec_id.as_deref();
    if job.try_overflow {
        match crate::turn_context::force_fold_active_branch(
            &job.commit.storage,
            &job.commit.thread_id,
            &job.commit.parent_id,
            job.commit.services.now_unix_ms(),
        ) {
            Ok(Some(committed_head)) => {
                complete_error_step_sync(
                    &job.commit.storage,
                    step_id,
                    bistre_protocol::RunStepStatus::Compacting,
                    &job.err,
                    job.commit.elapsed_ms,
                    None,
                );
                return StreamErrOutcome::OverflowCompacted { committed_head };
            }
            Ok(None) => {}
            Err(fold_err) => {
                crate::events::warn_err(&fold_err, "overflow compaction fold failed");
            }
        }
    }
    // Transport retry arm precedes `accumulated_res.is_some()` so transient 429/5xx on
    // continuation hops retry without dropping progress or bumping `auto_continue_count`.
    if let Some((retry_attempt, max_transport_retries)) = job.retry_budget
        && let Some(wait_ms) = compute_retry_backoff(
            &job.err,
            retry_attempt,
            max_transport_retries,
            &mut job.retry_started,
            &job.commit.run_id,
        )
    {
        complete_error_step_sync(
            &job.commit.storage,
            step_id,
            bistre_protocol::RunStepStatus::Retrying,
            &job.err,
            job.commit.elapsed_ms,
            Some(wait_ms),
        );
        return StreamErrOutcome::Retry {
            wait_ms,
            retry_started: job.retry_started,
            accumulated_res: job.accumulated_res.map(Box::new),
            err: job.err,
        };
    }
    if let Some(mut partial) = job.accumulated_res {
        partial.disposition = if job.state_cancelled || partial.is_cancelled() {
            crate::wire_stream::StreamDisposition::Cancelled
        } else {
            crate::wire_stream::StreamDisposition::Interrupted
        };
        complete_error_step_sync(
            &job.commit.storage,
            step_id,
            bistre_protocol::RunStepStatus::Incomplete,
            &job.err,
            job.commit.elapsed_ms,
            None,
        );
        let reason = job
            .state_incomplete_reason
            .or_else(|| classify_incomplete(&partial))
            .unwrap_or(IncompleteReason::StreamInterrupted);
        emit_diag_logged(
            &job.commit.storage,
            &job.commit.events_tx,
            Some(job.commit.thread_id.clone()),
            reason.diagnostic_key(),
            reason.detail_code().map(ToOwned::to_owned),
        );
        drop(commit_reply_if_nonempty_sync(
            &job.commit,
            job.any_cost_known,
            &mut partial,
            true,
            None,
        ));
        return StreamErrOutcome::PartialCommitted {
            reason,
            retry_started: job.retry_started,
        };
    }
    complete_error_step_sync(
        &job.commit.storage,
        step_id,
        bistre_protocol::RunStepStatus::Failed,
        &job.err,
        job.commit.elapsed_ms,
        None,
    );
    StreamErrOutcome::Failed {
        retry_started: job.retry_started,
        err: job.err,
    }
}

fn complete_error_step_sync(
    storage: &bistre_storage::StorageHandle,
    id: Option<&str>,
    status: bistre_protocol::RunStepStatus,
    err: &BistreError,
    ms: i64,
    retry_ms: Option<u64>,
) {
    #[derive(serde::Serialize)]
    struct ErrorStepOutput<'a> {
        error: &'a str,
        #[serde(skip_serializing_if = "Option::is_none")]
        retry_in_ms: Option<u64>,
    }
    if let Some(id) = id {
        let out = match serde_json::to_string(&ErrorStepOutput {
            error: err.key.as_key(),
            retry_in_ms: retry_ms,
        }) {
            Ok(json) => json,
            Err(ser_err) => {
                tracing::warn!(%ser_err, "failed to serialize error step output");
                "{}".to_owned()
            }
        };
        note_write(
            "run_step_complete",
            storage.complete_run_step(id.to_owned(), status, out, ms),
        );
    }
}
