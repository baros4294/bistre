//! Step preparation and streaming execution helpers for [`super::engine_runs::DurableRun`].

use std::sync::Mutex;
use std::time::Instant;

use bistre_protocol::{
    BistreResult, NodeRecord, ReasoningEffort, SpendPurpose, ThreadMode, TrustPreset,
    lock_or_recover,
};
use bistre_storage::wal_maintenance::{ChunkKind, StagedChunkWrite, StreamingWalCheckpointer};

use super::engine_runs::{DurableRun, PreparedStep, StepPrep};
use crate::agent_tools::ActiveToolCatalog;
use crate::continuation::{IncompleteReason, append_recovery_turns, step_down_reasoning_effort};
use crate::events::{emit, note_write};
use crate::replay_policy::ReplayContext;
use crate::turn_context::{
    DELTA_FRAME, compact_before_send, emit_delta, load_turn_context_with, near_context_limit,
    reserve_paid_request, utc_now_unix_ms,
};
use crate::{Arc, EngineEvent, GenerationParams, compaction, providers};

impl DurableRun<'_> {
    pub(super) async fn prepare_step(&mut self) -> StepPrep {
        let prov_adv =
            crate::provider_prefs::load_provider_advanced(self.storage, &self.provider.id);
        let snap = self.services.pricing.snapshot();
        let ctx_window = prov_adv
            .context_tokens(self.model, snap.lookup(&self.scope, self.model))
            .map(u64::from);
        let (mut history, thread_mode, loaded_prompt) = match load_turn_context_with(
            self.storage,
            self.thread_id,
            &self.current_parent_id,
            self.system_prompt,
            core::mem::take(&mut self.resume_paused),
        ) {
            Ok(ctx) => ctx,
            Err(err) => {
                self.emit_fatal(err, None);
                return StepPrep::Stop;
            }
        };
        let effective_system_prompt = match &self.frozen_system_prompt {
            Some((m, cached)) if *m == thread_mode => cached.clone(),
            _ => {
                self.frozen_system_prompt = Some((thread_mode, loaded_prompt.clone()));
                loaded_prompt
            }
        };
        let step_gen_params = self.apply_recovery_seed(&mut history);
        crate::media_wire::carry_generated_media(&mut history, self.reads);
        crate::turn_context::apply_media_fallbacks(
            self.storage,
            self.services,
            self.provider,
            self.reads,
            &mut history,
        )
        .await;
        let tool_catalog =
            self.build_tool_catalog(thread_mode, &effective_system_prompt, &history, ctx_window);
        let tools_wire = tool_catalog.wire_tools_for_dialect(self.provider.dialect);
        let tools_canonical = tool_catalog.canonical_json();
        let prov_overrides =
            match crate::provider_prefs::load_provider_overrides(self.storage, &self.provider.id) {
                Ok(o) => o,
                Err(err) => {
                    self.emit_fatal(err, None);
                    return StepPrep::Stop;
                }
            };
        if self.maybe_precompact(
            ctx_window,
            &effective_system_prompt,
            &history,
            &tool_catalog,
        ) {
            return StepPrep::RetryLoop;
        }
        if !self.wait_shared_provider_backoff().await {
            return StepPrep::Stop;
        }
        let Some((reservation, estimated_input_tokens)) = self
            .reserve_step_budget(&prov_adv, &effective_system_prompt, &history)
            .await
        else {
            return StepPrep::Stop;
        };
        let replay_ctx = ReplayContext::new(
            self.provider.dialect,
            &self.provider.id,
            self.model,
            &effective_system_prompt,
            &tools_canonical,
            Some(self.thread_id),
        );
        let store_enabled = crate::provider_prefs::stores_on_server(
            self.stateless_default,
            self.provider.use_server_state_cache,
        );
        let filtered = crate::turn_context::history_has_client_filter(self.storage, self.thread_id);
        let chain = prov_adv
            .use_stateful_chaining
            .then(|| {
                crate::replay_policy::chain_plan_guarded(
                    &history,
                    &replay_ctx,
                    store_enabled,
                    filtered,
                )
            })
            .flatten();
        StepPrep::Ready(Box::new(PreparedStep {
            prov_adv,
            prov_overrides,
            ctx_window,
            effective_system_prompt,
            history,
            step_gen_params,
            tool_catalog,
            tools_wire,
            replay_ctx,
            store_enabled,
            chain,
            estimated_input_tokens,
            reservation,
        }))
    }

    fn maybe_precompact(
        &mut self,
        ctx_window: Option<u64>,
        effective_system_prompt: &str,
        history: &[NodeRecord],
        tool_catalog: &ActiveToolCatalog,
    ) -> bool {
        if self.overflow_compacted {
            return false;
        }
        let Some(ctx_limit) = ctx_window else {
            return false;
        };
        let est = compaction::estimate_branch_tokens_for_model(
            effective_system_prompt,
            history,
            Some(self.model),
        )
        .saturating_add(tool_catalog.schema_tokens(Some(self.model)));
        if !near_context_limit(self.storage, est, ctx_limit) {
            return false;
        }
        self.overflow_compacted = true;
        if let Some(summary_id) = compact_before_send(
            self.storage,
            self.events_tx,
            self.thread_id,
            &self.current_parent_id,
        ) {
            self.current_parent_id = summary_id;
            return true;
        }
        false
    }

    async fn reserve_step_budget(
        &mut self,
        prov_adv: &crate::provider_prefs::ProviderAdvancedPrefs,
        effective_system_prompt: &str,
        history: &[NodeRecord],
    ) -> Option<(Option<crate::wallet::SpendReservation>, u64)> {
        if self.is_local {
            return Some((None, 0));
        }
        match reserve_paid_request(
            self.storage,
            self.services,
            self.thread_id,
            self.provider,
            prov_adv,
            self.model,
            effective_system_prompt,
            history,
            SpendPurpose::Chat,
        )
        .await
        {
            Ok((r, est)) => Some((Some(r), est)),
            Err(err) => {
                self.emit_fatal(err, Some(self.run_id.to_owned()));
                None
            }
        }
    }

    fn apply_recovery_seed(&mut self, history: &mut Vec<NodeRecord>) -> GenerationParams {
        let mut params = self.gen_params.clone();
        if let Some(ref acc) = self.accumulated_res {
            let reason = self
                .incomplete_reason
                .unwrap_or(IncompleteReason::StreamInterrupted);
            append_recovery_turns(
                history,
                self.thread_id,
                &acc.full_text,
                &acc.thinking_text,
                reason,
            );
            if self.consecutive_thinking_only >= 2
                && let Some(stepped) = step_down_reasoning_effort(params.reasoning_effort.as_str())
            {
                params.reasoning_effort = ReasoningEffort::parse(stepped);
            }
        } else if let Some(seed) = self.continuation_seed.take() {
            append_recovery_turns(
                history,
                self.thread_id,
                &seed.partial_text,
                &seed.thinking_text,
                seed.reason,
            );
            if seed.reason == IncompleteReason::ThinkingOnlyStop {
                self.consecutive_thinking_only = 1;
            }
        }
        params
    }

    fn build_tool_catalog(
        &mut self,
        thread_mode: ThreadMode,
        effective_system_prompt: &str,
        history: &[NodeRecord],
        ctx_window: Option<u64>,
    ) -> ActiveToolCatalog {
        let mut catalog = match crate::agent_tools::resolve_active_tool_catalog(
            self.storage,
            Some(self.thread_id),
            thread_mode,
        ) {
            Ok(cat) => cat,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "active tool catalog unavailable; continuing without tools"
                );
                ActiveToolCatalog::default()
            }
        };
        if let Some(root) = &self.run_policy.sandbox {
            catalog.workspace_root = Some(root.clone());
            catalog.workspace_roots = vec![root.clone()];
        }
        if catalog.workspace_root.is_some() {
            self.last_workspace_root.clone_from(&catalog.workspace_root);
        }
        crate::agent_tools::offer_turn_tools(
            &mut catalog,
            self.storage,
            self.thread_id,
            thread_mode,
            history,
        );
        let pre_est = compaction::estimate_branch_tokens_for_model(
            effective_system_prompt,
            history,
            Some(self.model),
        )
        .saturating_add(catalog.schema_tokens(Some(self.model)));
        crate::agent_tools::offer_dynamic_turn_tools(
            &mut catalog,
            &self.services.bg_tasks,
            self.thread_id,
            thread_mode,
            pre_est,
            ctx_window,
            &mut self.task_control_offered,
            &mut self.prune_offered,
        );
        catalog
    }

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
        providers::StreamRequestOptions {
            replay_ctx: Some(&step.replay_ctx),
            tools_wire: (!step.tools_wire.is_empty()).then_some(step.tools_wire.as_slice()),
            previous_server_id: step.chain.as_ref().map(|c| c.previous_id.as_str()),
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
            model_supports_reasoning: self.model_rates.and_then(|r| r.reasoning),
            cached_caps,
            disable_continuation: false,
            disable_prompt_cache: false,
            flatten_tool_history: step.tools_wire.is_empty() && step.chain.is_none(),
        }
    }

    fn queue_wal_batch(&self, batch: Vec<StagedChunkWrite>) {
        if !batch.is_empty()
            && let Err(err) = self.storage.append_agent_run_chunks_queued(batch)
        {
            note_write::<()>("agent_run_chunks", Err(err));
        }
    }

    pub(super) async fn stream_one_llm_call(
        &self,
        step: &PreparedStep,
        request_id: &str,
    ) -> (BistreResult<providers::StreamOutcome>, i64) {
        let step_started = Instant::now();
        let wal_ck = Mutex::new(StreamingWalCheckpointer::default());
        let pending_delta = Mutex::new(String::new());
        let pending_thinking = Mutex::new(String::new());
        let actions = &self.services.host_actions;
        let transient_shots = actions.take_transient_screenshots(self.run_id);
        let stream_opts = self.build_stream_options(step, request_id, &transient_shots);
        let push_chunk = |kind: ChunkKind, chunk: &str, dest: &Mutex<String>| {
            let ts_ms = step_started.elapsed().as_secs_f64() * 1_000.0;
            let batch = {
                let mut ck = lock_or_recover(&wal_ck, "wal_checkpointer");
                let (normalized, batch) = ck.on_chunk(self.run_id, kind, chunk, ts_ms);
                lock_or_recover(dest, "pending_chunk").push_str(normalized.as_ref());
                batch
            };
            self.queue_wal_batch(batch);
        };
        let nid = &self.current_stream_node_id;
        let flush_frame = || {
            let text = core::mem::take(&mut *lock_or_recover(&pending_delta, "pending_delta"));
            emit_delta(self.events_tx, self.thread_id, nid, text);
            let delta =
                core::mem::take(&mut *lock_or_recover(&pending_thinking, "pending_thinking"));
            if !delta.is_empty() {
                let ev = EngineEvent::ThinkingDelta {
                    thread_id: self.thread_id.to_owned(),
                    node_id: nid.clone(),
                    delta,
                };
                emit(self.events_tx, ev);
            }
            let tick_ms = step_started.elapsed().as_secs_f64() * 1_000.0;
            let batch = lock_or_recover(&wal_ck, "wal_checkpointer").on_tick(tick_ms);
            self.queue_wal_batch(batch);
        };
        let outcome = {
            let stream = providers::stream_completion_with_options(
                &self.services.http,
                self.provider,
                self.keys,
                self.model,
                &step.effective_system_prompt,
                &step.history,
                step.step_gen_params.clone(),
                Some(&self.services.data_dir),
                &stream_opts,
                self.cancel_flag,
                |chunk| push_chunk(ChunkKind::Text, chunk, &pending_delta),
                |chunk| push_chunk(ChunkKind::Thinking, chunk, &pending_thinking),
            );
            tokio::pin!(stream);
            let mut frame = tokio::time::interval(DELTA_FRAME);
            frame.set_missed_tick_behavior(tokio::time::MissedTickBehavior::Skip);
            loop {
                tokio::select! {
                    out = &mut stream => break out,
                    _ = frame.tick() => flush_frame(),
                }
            }
        };
        let end_ms = step_started.elapsed().as_secs_f64() * 1_000.0;
        let final_batch = {
            let mut ck = lock_or_recover(&wal_ck, "wal_checkpointer");
            let mut finish_kind = |kind: ChunkKind, dest: &Mutex<String>| {
                let (tail, batch) = ck.finish(self.run_id, kind, end_ms);
                if let Some(t) = tail {
                    lock_or_recover(dest, "pending_chunk").push_str(t);
                }
                batch
            };
            let mut batch = finish_kind(ChunkKind::Text, &pending_delta);
            batch.extend(finish_kind(ChunkKind::Thinking, &pending_thinking));
            batch
        };
        flush_frame();
        if !final_batch.is_empty() {
            let s = Arc::clone(self.storage);
            let res =
                crate::off_worker::blocking(move || s.append_agent_run_chunks(final_batch)).await;
            note_write("agent_run_chunks", res);
        }
        let elapsed_ms = i64::try_from(step_started.elapsed().as_millis()).unwrap_or(i64::MAX);
        (outcome, elapsed_ms)
    }
}
