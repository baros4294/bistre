//! Durable streaming run loop, retry/backoff, and write-mode prompt assembly for `InProcessEngine`.

use super::{
    AgentRunUpdate, Arc, AtomicBool, DiagnosticKey, EngineEvent, GenerationParams, KeyRing,
    MoneyMicros, Ordering, ProviderProfile, RunStepKind, StorageHandle, ToolRiskTier, Uuid, agent,
    broadcast, compaction, providers, registry,
};
use crate::events::{emit, emit_logged, note_write};
use crate::turn_context::{
    DELTA_FRAME, Steering, compact_before_send, emit_delta, finish_run, is_auto_retryable,
    near_context_limit,
};
pub(crate) use crate::turn_context::{
    StreamServices, UNLIMITED_RUN_STEPS, UnpricedAllowances, load_turn_context,
    load_turn_context_with, reserve_paid_request, utc_day_start_unix_ms, utc_now_unix_ms,
    with_user_name,
};

#[expect(
    clippy::too_many_arguments,
    clippy::too_many_lines,
    clippy::cognitive_complexity,
    reason = "One linear state loop: stream commit, Wallet Shield re-check, and steering."
)]
pub(crate) async fn execute_durable_stream_loop(
    storage: &Arc<StorageHandle>,
    services: &StreamServices,
    events_tx: &broadcast::Sender<EngineEvent>,
    cancel_flag: &Arc<AtomicBool>,
    thread_id: &str,
    run_id: &str,
    mut current_parent_id: String,
    mut current_stream_node_id: String,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    system_prompt: &str,
    gen_params: GenerationParams,
    stateless_default: bool,
    max_steps: u32,
    mut continuation_seed: Option<crate::continuation::ContinuationSeed>,
) -> (String, bool) {
    let mut step_index: u32 = 0;
    let mut run_step_seq: u32 = 0;
    let mut total_cost = MoneyMicros::ZERO;
    let run_started = std::time::Instant::now();
    let mut cum_in_tokens: u64 = 0;
    let mut cum_cached_tokens: u64 = 0;
    let mut cum_out_tokens: u64 = 0;
    let mut last_ctx_tokens: u64 = 0;
    let mut any_cost_known = false;
    let mut task_control_offered = false;
    let mut prune_offered = false;
    let mut cancelled = false;
    let mut failed_key: Option<String> = None;
    let mut retry_attempt: u32 = 0;
    // When the current streak of retryable failures began (the retry budget is wall-clock).
    let mut retry_started: Option<std::time::Instant> = None;
    let mut overflow_compacted = false;
    let mut consecutive_tool_failures: u32 = 0;
    let mut reactive_wakeups: u32 = 0;
    let persistent_mode = crate::goal::is_persistent_mode(storage, thread_id);
    let mut auto_continue_count: u32 = 0;
    let mut consecutive_thinking_only: u32 = 0;
    let mut accumulated_res: Option<providers::StreamOutcome> = None;
    let mut incomplete_reason: Option<crate::continuation::IncompleteReason> = None;
    let is_local = crate::net::is_loopback_url(&provider.base_url);
    // A Custom provider speaks the API format chosen in its Advanced settings.
    let initial_adv = crate::provider_prefs::load_provider_advanced(storage, &provider.id);
    let wired = initial_adv.speaking(provider);
    let scope = registry::CatalogScope::of(&wired);
    let raw_rates = services.pricing.rates_for(&scope, model).await;
    let model_rates = initial_adv.resolve_rates(model, raw_rates);
    let wired = crate::media_gen::chat_wire_for(wired, model_rates.as_ref());
    let provider = &wired;
    // A model that writes no text answers through its media API instead of chat.
    if let Some(media_cancelled) = crate::turn_context::try_run_media_route(
        storage,
        services,
        events_tx,
        cancel_flag,
        thread_id,
        run_id,
        &current_parent_id,
        provider,
        keys,
        model,
        model_rates,
    )
    .await
    {
        return (current_stream_node_id, media_cancelled);
    }
    let media_out = initial_adv
        .output_modalities(model, model_rates)
        .unwrap_or_default();
    let reads = model_rates.and_then(|r| r.input_modalities);
    let catalog_voice = services
        .pricing
        .snapshot()
        .voice(model)
        .map(ToOwned::to_owned);
    let media_pick = crate::media_gen::load_media_pick(storage);

    let run_policy = agent::RunApprovalPolicy::load(storage, run_id);
    // Set when the next step resumes a paused turn (its reply is sent back as-is).
    let mut resume_paused = false;
    let mut last_workspace_root: Option<std::path::PathBuf> = None;
    // F-03: freeze `effective_system_prompt` per run (rebuilding only on mode switch) so mid-run
    // AGENTS.md/memory edits never invalidate the provider KV prefix cache.
    let mut frozen_system_prompt: Option<(bistre_protocol::ThreadMode, String)> = None;
    // F-07: deterministic loop breaker for consecutive identical tool-call batches.
    let mut last_tool_batch_sig: Option<String> = None;
    let mut repeated_tool_batch_count: u32 = 0;
    loop {
        let prov_adv = crate::provider_prefs::load_provider_advanced(storage, &provider.id);
        let ctx_window = prov_adv
            .context_tokens(model, services.pricing.snapshot().lookup(&scope, model))
            .map(u64::from);
        // A storage failure here stops the run before any request: never send a paid request
        // with a silently empty or partial history.
        let (history, thread_mode, loaded_system_prompt) = match load_turn_context_with(
            storage,
            thread_id,
            &current_parent_id,
            system_prompt,
            core::mem::take(&mut resume_paused),
        ) {
            Ok(ctx) => ctx,
            Err(err) => {
                failed_key = Some(err.key.as_key().to_owned());
                emit(
                    events_tx,
                    EngineEvent::DiagnosticRaised {
                        key: err.key,
                        detail_code: err.detail_code,
                    },
                );
                break;
            }
        };
        let effective_system_prompt = match &frozen_system_prompt {
            Some((cached_mode, cached_prompt)) if *cached_mode == thread_mode => {
                cached_prompt.clone()
            }
            _ => {
                frozen_system_prompt = Some((thread_mode, loaded_system_prompt.clone()));
                loaded_system_prompt
            }
        };
        let mut history = history;
        let mut step_gen_params = gen_params.clone();
        if let Some(ref acc) = accumulated_res {
            let reason = incomplete_reason
                .unwrap_or(crate::continuation::IncompleteReason::StreamInterrupted);
            crate::continuation::append_recovery_turns(
                &mut history,
                thread_id,
                &acc.full_text,
                &acc.thinking_text,
                reason,
            );
            if consecutive_thinking_only >= 2
                && let Some(stepped) = crate::continuation::step_down_reasoning_effort(
                    step_gen_params.reasoning_effort.as_str(),
                )
            {
                step_gen_params.reasoning_effort = bistre_protocol::ReasoningEffort::parse(stepped);
            }
        } else if let Some(seed) = continuation_seed.take() {
            crate::continuation::append_recovery_turns(
                &mut history,
                thread_id,
                &seed.partial_text,
                &seed.thinking_text,
                seed.reason,
            );
            if seed.reason == crate::continuation::IncompleteReason::ThinkingOnlyStop {
                consecutive_thinking_only = 1;
            }
        }
        crate::media_wire::carry_generated_media(&mut history, reads);
        crate::turn_context::apply_media_fallbacks(
            storage,
            services,
            provider,
            reads,
            &mut history,
        )
        .await;
        let mut tool_catalog = match crate::agent_tools::resolve_active_tool_catalog(
            storage,
            Some(thread_id),
            thread_mode,
        ) {
            Ok(cat) => cat,
            Err(err) => {
                tracing::warn!(
                    key = err.key.as_key(),
                    "active tool catalog unavailable; continuing without tools"
                );
                crate::agent_tools::ActiveToolCatalog::default()
            }
        };
        // A run in its own worktree works there, never in the folders the app has open.
        if let Some(root) = &run_policy.sandbox {
            tool_catalog.workspace_root = Some(root.clone());
            tool_catalog.workspace_roots = vec![root.clone()];
        }
        if tool_catalog.workspace_root.is_some() {
            last_workspace_root.clone_from(&tool_catalog.workspace_root);
        }
        crate::agent_tools::offer_turn_tools(
            &mut tool_catalog,
            storage,
            thread_id,
            thread_mode,
            &history,
        );
        let pre_est_tokens = compaction::estimate_branch_tokens_for_model(
            &effective_system_prompt,
            &history,
            Some(model),
        )
        .saturating_add(tool_catalog.schema_tokens(Some(model)));
        crate::agent_tools::offer_dynamic_turn_tools(
            &mut tool_catalog,
            &services.bg_tasks,
            thread_id,
            thread_mode,
            pre_est_tokens,
            ctx_window,
            &mut task_control_offered,
            &mut prune_offered,
        );
        let tools_wire = tool_catalog.wire_tools_for_dialect(provider.dialect);
        let tools_canonical = tool_catalog.canonical_json();
        // Custom headers/body are validated before anything is reserved or sent.
        let prov_overrides =
            match crate::provider_prefs::load_provider_overrides(storage, &provider.id) {
                Ok(o) => o,
                Err(err) => {
                    failed_key = Some(err.key.as_key().to_owned());
                    emit(
                        events_tx,
                        EngineEvent::DiagnosticRaised {
                            key: err.key,
                            detail_code: err.detail_code,
                        },
                    );
                    break;
                }
            };
        // Proactive auto-compaction before reserving spend or recording the LLM step.
        if !overflow_compacted && let Some(ctx_limit) = ctx_window {
            // The tool schemas are part of every request too.
            let est_tokens = compaction::estimate_branch_tokens_for_model(
                &effective_system_prompt,
                &history,
                Some(model),
            )
            .saturating_add(tool_catalog.schema_tokens(Some(model)));
            if near_context_limit(storage, est_tokens, ctx_limit) {
                overflow_compacted = true;
                if let Some(summary_id) =
                    compact_before_send(storage, events_tx, thread_id, &current_parent_id)
                {
                    current_parent_id = summary_id;
                    continue;
                }
            }
        }
        // A wait another run was told about for this provider holds this run too (before
        // reserving spend or recording an active LLM step); `Retry now` sends at once, whereas
        // cancelling this run leaves the shared provider backoff intact for other runs.
        if let Some(wait) = services
            .provider_backoff
            .remaining(&provider.id, std::time::Instant::now())
        {
            tokio::select! {
                () = tokio::time::sleep(wait) => {}
                () = services.wake.notified() => {
                    if !cancel_flag.load(Ordering::SeqCst) {
                        services.provider_backoff.clear(&provider.id);
                    }
                }
            }
            if cancel_flag.load(Ordering::SeqCst) {
                cancelled = true;
                break;
            }
        }
        // Wallet Shield: reserve spend for this paid request before it is sent (fail closed).
        let mut estimated_input_tokens = 0_u64;
        let mut reservation = if is_local {
            None
        } else {
            match reserve_paid_request(
                storage,
                services,
                thread_id,
                provider,
                &prov_adv,
                model,
                &effective_system_prompt,
                &history,
                bistre_protocol::SpendPurpose::Chat,
            )
            .await
            {
                Ok((r, input_estimate)) => {
                    estimated_input_tokens = input_estimate;
                    Some(r)
                }
                Err(err) => {
                    failed_key = Some(err.key.as_key().to_owned());
                    emit(
                        events_tx,
                        EngineEvent::DiagnosticRaised {
                            key: err.key,
                            detail_code: Some(run_id.to_owned()),
                        },
                    );
                    break;
                }
            }
        };
        let step_started = std::time::Instant::now();
        run_step_seq = run_step_seq.saturating_add(1);
        let step_rec = note_write(
            "run_step_record",
            storage.record_run_step(
                run_id.to_owned(),
                run_step_seq,
                RunStepKind::LlmCall,
                model.to_owned(),
                ToolRiskTier::Tier0ReadOnly,
                format!("{run_id}:llm:{step_index}"),
                "running".to_owned(),
                serde_json::json!({ "model": model, "provider": provider.id }).to_string(),
                "{}".to_owned(),
                0,
                None,
            ),
        );

        let delta_tx = events_tx.clone();
        let delta_thread = thread_id.to_owned();
        let delta_node = current_stream_node_id.clone();
        let think_tx = events_tx.clone();
        let think_thread = thread_id.to_owned();
        let think_node = current_stream_node_id.clone();
        let buf_storage = Arc::clone(storage);
        let buf_run_id = run_id.to_owned();
        // AE-4: O(1) append-only WAL chunk checkpointer with CRLF normalization and group-commit staging.
        let wal_checkpointer = std::sync::Mutex::new(
            bistre_storage::wal_maintenance::StreamingWalCheckpointer::default(),
        );
        // Coalesce text and thinking deltas to one event each per frame (DELTA_FRAME) so a fast
        // stream cannot overrun the bounded event bus. A frame ticker beside the stream flushes
        // them, so the last text of a burst is shown within a frame even when the provider then
        // pauses.
        let pending_delta = std::sync::Mutex::new(String::new());
        let pending_thinking = std::sync::Mutex::new(String::new());

        let replay_ctx = crate::replay_policy::ReplayContext::new(
            provider.dialect,
            &provider.id,
            model,
            &effective_system_prompt,
            &tools_canonical,
            Some(thread_id),
        );
        let reply_prefill = crate::provider_prefs::load_thread_reply_prefill(storage, thread_id);
        let store_enabled = crate::provider_prefs::stores_on_server(
            stateless_default,
            provider.use_server_state_cache,
        );
        // Chain only when this request stores and no client-side history filter diverged.
        let history_filtered = crate::turn_context::history_has_client_filter(storage, thread_id);
        let chain = if prov_adv.use_stateful_chaining {
            crate::replay_policy::chain_plan_guarded(
                &history,
                &replay_ctx,
                store_enabled,
                history_filtered,
            )
        } else {
            None
        };
        let cached_caps = crate::capability_cache::active_capabilities(
            storage,
            provider.dialect,
            &provider.base_url,
            model,
            utc_now_unix_ms(),
        );
        let request_id = if auto_continue_count == 0 {
            format!("{run_id}:llm:{step_index}")
        } else {
            format!("{run_id}:llm:{step_index}:c{auto_continue_count}")
        };
        let transient_shots = services.host_actions.take_transient_screenshots(run_id);
        let stream_opts = providers::StreamRequestOptions {
            replay_ctx: Some(&replay_ctx),
            tools_wire: (!tools_wire.is_empty()).then_some(tools_wire.as_slice()),
            previous_server_id: chain.as_ref().map(|c| c.previous_id.as_str()),
            chain_first_new_index: chain.as_ref().map_or(0, |c| c.first_new_index),
            store: store_enabled,
            anthropic_cache_1h: prov_adv.anthropic_cache_1h,
            anthropic_server_compaction: prov_adv.enable_server_compaction,
            endpoint_path: prov_adv.endpoint_path.as_deref(),
            auth_mode: prov_adv.auth_mode,
            disable_legacy_fallback: !prov_adv.use_legacy_fallback,
            reply_prefill,
            anthropic_beta_headers: Vec::new(),
            extra_headers: prov_overrides.headers,
            extra_body_fields: prov_overrides.body_fields,
            media_out,
            reads,
            voice: media_pick
                .audio
                .voice
                .as_deref()
                .or(catalog_voice.as_deref()),
            media_pick: media_pick.clone(),
            provider_tools: crate::turn_context::provider_tools_on(
                storage,
                thread_id,
                &prov_adv,
                tool_catalog.trust_preset != bistre_protocol::TrustPreset::Off,
            ),
            paid_tools: crate::paid_tools::paid_tools(
                &prov_adv,
                provider.dialect,
                model_rates.as_ref(),
                tool_catalog.trust_preset != bistre_protocol::TrustPreset::Off,
                crate::turn_context::spending_capped(storage, thread_id),
            ),
            raw_request_id: Some(&request_id),
            transient_images_b64: &transient_shots,
            service_tier: prov_adv.service_tier,
            background_long_decode: prov_adv.background_long_decode,
            model_supports_reasoning: model_rates.and_then(|r| r.reasoning),
            cached_caps,
            disable_continuation: false,
            disable_prompt_cache: false,
            flatten_tool_history: tools_wire.is_empty() && chain.is_none(),
        };
        let flush_frame = || {
            let text = core::mem::take(&mut *bistre_protocol::lock_or_recover(
                &pending_delta,
                "pending_delta",
            ));
            emit_delta(&delta_tx, &delta_thread, &delta_node, text);
            let thinking = core::mem::take(&mut *bistre_protocol::lock_or_recover(
                &pending_thinking,
                "pending_thinking",
            ));
            if !thinking.is_empty() {
                emit(
                    &think_tx,
                    EngineEvent::ThinkingDelta {
                        thread_id: think_thread.clone(),
                        node_id: think_node.clone(),
                        delta: thinking,
                    },
                );
            }
            let tick_ms = step_started.elapsed().as_secs_f64() * 1_000.0;
            let tick_batch =
                bistre_protocol::lock_or_recover(&wal_checkpointer, "wal_checkpointer")
                    .on_tick(tick_ms);
            if !tick_batch.is_empty()
                && let Err(err) = buf_storage.append_agent_run_chunks_queued(tick_batch)
            {
                note_write::<()>("agent_run_chunks", Err(err));
            }
        };
        let outcome = {
            let stream = providers::stream_completion_with_options(
                &services.http,
                provider,
                keys,
                model,
                &effective_system_prompt,
                &history,
                step_gen_params,
                Some(&services.data_dir),
                &stream_opts,
                cancel_flag,
                |chunk| {
                    let ts_ms = step_started.elapsed().as_secs_f64() * 1_000.0;
                    let batch = {
                        let mut ck =
                            bistre_protocol::lock_or_recover(&wal_checkpointer, "wal_checkpointer");
                        let (normalized, batch) = ck.on_chunk(
                            &buf_run_id,
                            bistre_storage::wal_maintenance::ChunkKind::Text,
                            chunk,
                            ts_ms,
                        );
                        bistre_protocol::lock_or_recover(&pending_delta, "pending_delta")
                            .push_str(normalized.as_ref());
                        batch
                    };
                    if !batch.is_empty()
                        && let Err(err) = buf_storage.append_agent_run_chunks_queued(batch)
                    {
                        note_write::<()>("agent_run_chunks", Err(err));
                    }
                },
                |thinking_chunk| {
                    let ts_ms = step_started.elapsed().as_secs_f64() * 1_000.0;
                    let batch = {
                        let mut ck =
                            bistre_protocol::lock_or_recover(&wal_checkpointer, "wal_checkpointer");
                        let (normalized, batch) = ck.on_chunk(
                            &buf_run_id,
                            bistre_storage::wal_maintenance::ChunkKind::Thinking,
                            thinking_chunk,
                            ts_ms,
                        );
                        bistre_protocol::lock_or_recover(&pending_thinking, "pending_thinking")
                            .push_str(normalized.as_ref());
                        batch
                    };
                    if !batch.is_empty()
                        && let Err(err) = buf_storage.append_agent_run_chunks_queued(batch)
                    {
                        note_write::<()>("agent_run_chunks", Err(err));
                    }
                },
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
        // Flush the last partial frame and finalize staged WAL chunks off-worker.
        let end_ms = step_started.elapsed().as_secs_f64() * 1_000.0;
        let final_wal_batch = {
            let mut ck = bistre_protocol::lock_or_recover(&wal_checkpointer, "wal_checkpointer");
            let (text_tail, mut batch) = ck.finish(
                &buf_run_id,
                bistre_storage::wal_maintenance::ChunkKind::Text,
                end_ms,
            );
            if let Some(tail) = text_tail {
                bistre_protocol::lock_or_recover(&pending_delta, "pending_delta").push_str(tail);
            }
            let (think_tail, think_batch) = ck.finish(
                &buf_run_id,
                bistre_storage::wal_maintenance::ChunkKind::Thinking,
                end_ms,
            );
            if let Some(tail) = think_tail {
                bistre_protocol::lock_or_recover(&pending_thinking, "pending_thinking")
                    .push_str(tail);
            }
            batch.extend(think_batch);
            batch
        };
        flush_frame();
        if !final_wal_batch.is_empty() {
            let flush_storage = Arc::clone(storage);
            let res = crate::off_worker::blocking(move || {
                flush_storage.append_agent_run_chunks(final_wal_batch)
            })
            .await;
            note_write("agent_run_chunks", res);
        }

        let elapsed_ms = i64::try_from(step_started.elapsed().as_millis()).unwrap_or(i64::MAX);
        let mut committed_assistant_id: Option<String> = None;
        let mut pending_tool_calls: Vec<crate::replay_policy::StoredToolCall> = Vec::new();
        let mut paused_turn = false;
        let mut abnormal_stop = false;

        match outcome {
            Ok(mut res) => {
                retry_attempt = 0;
                retry_started = None;
                pending_tool_calls.clone_from(&res.tool_calls);
                crate::turn_context::finalize_step_usage_and_heals(
                    storage,
                    services,
                    events_tx,
                    provider,
                    model,
                    run_id,
                    is_local,
                    estimated_input_tokens,
                    &mut res,
                );
                let rates = prov_adv
                    .resolve_rates(model, services.pricing.snapshot().lookup(&scope, model));
                let cost = providers::estimate_cost_micros(provider, rates, &res.usage);
                res.usage.estimated_cost_micros = cost.unwrap_or(MoneyMicros::ZERO);
                cancelled = res.cancelled;
                total_cost = total_cost.saturating_add(res.usage.estimated_cost_micros);
                any_cost_known |= cost.is_some();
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
                    last_ctx_tokens = ctx_this_turn;
                }
                cum_in_tokens = cum_in_tokens.saturating_add(res.usage.input_tokens);
                cum_cached_tokens = cum_cached_tokens.saturating_add(res.usage.cached_input_tokens);
                cum_out_tokens = cum_out_tokens.saturating_add(res.usage.output_tokens);
                if let Some(ref st) = step_rec {
                    note_write(
                        "run_step_complete",
                        storage.complete_run_step(
                            st.id.clone(),
                            if res.cancelled {
                                "cancelled".to_owned()
                            } else {
                                "completed".to_owned()
                            },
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
                let settle_status = if res.cancelled {
                    "cancelled".to_owned()
                } else {
                    "settled".to_owned()
                };
                // Settle this HTTP request's Wallet Shield reservation before any continuation POST.
                if has_billed_usage
                    || !res.full_text.trim().is_empty()
                    || !res.thinking_text.trim().is_empty()
                    || !res.tool_calls.is_empty()
                    || !res.media.is_empty()
                {
                    crate::run_commit::settle_chat_spend(
                        storage,
                        events_tx,
                        reservation.take(),
                        thread_id,
                        &provider.id,
                        model,
                        &request_id,
                        &res.usage,
                        &settle_status,
                    );
                }
                let mut combined = match accumulated_res.take() {
                    Some(mut acc) => {
                        crate::continuation::stitch_outcome(&mut acc, res);
                        acc
                    }
                    None => res,
                };
                // F-07: never execute or commit half-streamed tool calls when the stream broke mid-flight.
                if combined.interrupted {
                    combined.tool_calls.clear();
                }
                pending_tool_calls.clone_from(&combined.tool_calls);
                let step_incomplete = crate::continuation::classify_incomplete(&combined);
                if let Some(reason) = step_incomplete
                    && persistent_mode
                    && !combined.cancelled
                    && auto_continue_count < crate::continuation::MAX_AUTO_CONTINUATIONS
                {
                    auto_continue_count = auto_continue_count.saturating_add(1);
                    if reason == crate::continuation::IncompleteReason::ThinkingOnlyStop {
                        consecutive_thinking_only = consecutive_thinking_only.saturating_add(1);
                    } else {
                        consecutive_thinking_only = 0;
                    }
                    incomplete_reason = Some(reason);
                    emit_logged(
                        storage,
                        events_tx,
                        Some(thread_id.to_owned()),
                        EngineEvent::DiagnosticRaised {
                            key: DiagnosticKey::ProviderAutoContinuing,
                            detail_code: Some(format!(
                                "{auto_continue_count}/{}",
                                crate::continuation::MAX_AUTO_CONTINUATIONS
                            )),
                        },
                    );
                    accumulated_res = Some(combined);
                    continue;
                }
                auto_continue_count = 0;
                consecutive_thinking_only = 0;
                incomplete_reason = step_incomplete;
                if let Some(reason) = step_incomplete {
                    abnormal_stop = true;
                    emit_logged(
                        storage,
                        events_tx,
                        Some(thread_id.to_owned()),
                        EngineEvent::DiagnosticRaised {
                            key: reason.diagnostic_key(),
                            detail_code: reason.detail_code().map(ToOwned::to_owned),
                        },
                    );
                } else {
                    match combined.finish {
                        Some(crate::finish::FinishKind::Refusal) => {
                            abnormal_stop = true;
                            emit_logged(
                                storage,
                                events_tx,
                                Some(thread_id.to_owned()),
                                EngineEvent::DiagnosticRaised {
                                    key: DiagnosticKey::ProviderReplyRefused,
                                    detail_code: None,
                                },
                            );
                        }
                        Some(crate::finish::FinishKind::PauseTurn) => {
                            paused_turn = true;
                        }
                        _ => {}
                    }
                }
                if !combined.full_text.trim().is_empty()
                    || !combined.thinking_text.trim().is_empty()
                    || !combined.tool_calls.is_empty()
                    || !combined.media.is_empty()
                {
                    let origin = crate::replay_policy::TurnOriginMeta {
                        dialect: provider.dialect,
                        provider_id: provider.id.clone(),
                        model_id: model.to_owned(),
                        system_hash: replay_ctx.system_hash.clone(),
                        tools_hash: replay_ctx.tools_hash.clone(),
                    };
                    committed_assistant_id = crate::run_commit::commit_assistant_reply(
                        &crate::run_commit::AssistantCommitArgs {
                            storage,
                            services,
                            events_tx,
                            thread_id,
                            run_id,
                            parent_id: &current_parent_id,
                            provider,
                            model,
                            request_id: &request_id,
                            origin,
                            store_enabled,
                            elapsed_ms,
                            cost_known: cost.is_some(),
                        },
                        &mut combined,
                        &mut failed_key,
                    );
                }
            }
            Err(err)
                if err.key == DiagnosticKey::ProviderContextOverflow && !overflow_compacted =>
            {
                // Release pre-compaction spend reservation before compacting & retrying.
                drop(reservation);
                // One-shot in-flight overflow recovery: reversible compaction, then retry once.
                overflow_compacted = true;
                if let Some(ref st) = step_rec {
                    note_write(
                        "run_step_complete",
                        storage.complete_run_step(
                            st.id.clone(),
                            "retrying".to_owned(),
                            serde_json::json!({ "error": err.key.as_key() }).to_string(),
                            elapsed_ms,
                        ),
                    );
                }
                let recovered = compaction::recover_overflow_compaction(
                    storage,
                    events_tx,
                    thread_id,
                    &current_parent_id,
                );
                match recovered {
                    Ok(Some(summary_id)) => {
                        current_parent_id = summary_id;
                        continue;
                    }
                    Ok(None) => {
                        failed_key = Some(err.key.as_key().to_owned());
                        emit(
                            events_tx,
                            EngineEvent::DiagnosticRaised {
                                key: err.key,
                                detail_code: err.detail_code,
                            },
                        );
                        break;
                    }
                    Err(read_err) => {
                        failed_key = Some(read_err.key.as_key().to_owned());
                        emit(
                            events_tx,
                            EngineEvent::DiagnosticRaised {
                                key: read_err.key,
                                detail_code: read_err.detail_code,
                            },
                        );
                        break;
                    }
                }
            }
            Err(err) if accumulated_res.is_some() => {
                // An auto-continuation attempt failed after we already captured partial output or
                // thoughts: preserve and commit the partial turn immediately so nothing is lost
                // and the user can tap Continue.
                drop(reservation);
                if let Some(ref st) = step_rec {
                    note_write(
                        "run_step_complete",
                        storage.complete_run_step(
                            st.id.clone(),
                            "incomplete".to_owned(),
                            serde_json::json!({ "error": err.key.as_key() }).to_string(),
                            elapsed_ms,
                        ),
                    );
                }
                if let Some(mut partial) = accumulated_res.take() {
                    let reason = incomplete_reason
                        .or_else(|| crate::continuation::classify_incomplete(&partial))
                        .unwrap_or(crate::continuation::IncompleteReason::StreamInterrupted);
                    incomplete_reason = Some(reason);
                    emit_logged(
                        storage,
                        events_tx,
                        Some(thread_id.to_owned()),
                        EngineEvent::DiagnosticRaised {
                            key: reason.diagnostic_key(),
                            detail_code: reason.detail_code().map(ToOwned::to_owned),
                        },
                    );
                    let origin = crate::replay_policy::TurnOriginMeta {
                        dialect: provider.dialect,
                        provider_id: provider.id.clone(),
                        model_id: model.to_owned(),
                        system_hash: replay_ctx.system_hash.clone(),
                        tools_hash: replay_ctx.tools_hash.clone(),
                    };
                    drop(crate::run_commit::commit_assistant_reply(
                        &crate::run_commit::AssistantCommitArgs {
                            storage,
                            services,
                            events_tx,
                            thread_id,
                            run_id,
                            parent_id: &current_parent_id,
                            provider,
                            model,
                            request_id: &request_id,
                            origin,
                            store_enabled,
                            elapsed_ms,
                            cost_known: any_cost_known,
                        },
                        &mut partial,
                        &mut failed_key,
                    ));
                }
                break;
            }
            Err(err) if is_auto_retryable(&err) && !cancel_flag.load(Ordering::SeqCst) => {
                // Never hold Wallet Shield budget locked across a multi-minute backoff sleep.
                drop(reservation);
                match crate::reactive_wakeup::wait_retry_backoff(
                    storage,
                    services,
                    events_tx,
                    cancel_flag,
                    thread_id,
                    run_id,
                    &provider.id,
                    step_rec.as_ref().map(|s| s.id.as_str()),
                    elapsed_ms,
                    &err,
                    &mut retry_attempt,
                    &mut retry_started,
                )
                .await
                {
                    crate::reactive_wakeup::RetryWaitOutcome::Retry => continue,
                    crate::reactive_wakeup::RetryWaitOutcome::BudgetExhausted => {
                        failed_key = Some(err.key.as_key().to_owned());
                        break;
                    }
                    crate::reactive_wakeup::RetryWaitOutcome::Cancelled => {
                        cancelled = true;
                        break;
                    }
                }
            }
            Err(err) => {
                failed_key = Some(err.key.as_key().to_owned());
                if let Some(ref st) = step_rec {
                    note_write(
                        "run_step_complete",
                        storage.complete_run_step(
                            st.id.clone(),
                            "failed".to_owned(),
                            serde_json::json!({ "error": err.key.as_key() }).to_string(),
                            elapsed_ms,
                        ),
                    );
                }
                let ev = EngineEvent::DiagnosticRaised {
                    key: err.key,
                    detail_code: err.detail_code,
                };
                emit_logged(storage, events_tx, Some(thread_id.to_owned()), ev);
                break;
            }
        }

        if cancelled {
            break;
        }
        if max_steps > 0 && step_index >= max_steps {
            // The model still wanted to go on; the run says why it stopped.
            if !pending_tool_calls.is_empty() || paused_turn {
                failed_key = Some(DiagnosticKey::RunStepLimitReached.as_key().to_owned());
                let ev = EngineEvent::DiagnosticRaised {
                    key: DiagnosticKey::RunStepLimitReached,
                    detail_code: Some(format!("max_steps={max_steps}")),
                };
                emit_logged(storage, events_tx, Some(thread_id.to_owned()), ev);
            }
            break;
        }

        // A paused server-side turn (Anthropic `pause_turn`) continues by itself: the
        // paused reply goes back as the last assistant turn, bounded by the step limit.
        if pending_tool_calls.is_empty()
            && paused_turn
            && let Some(asst_id) = committed_assistant_id.clone()
        {
            current_parent_id = asst_id;
            resume_paused = true;
            step_index = step_index.saturating_add(1);
            current_stream_node_id = Uuid::now_v7().to_string();
            let next_start = EngineEvent::RunStarted {
                thread_id: thread_id.to_owned(),
                node_id: current_stream_node_id.clone(),
            };
            emit_logged(storage, events_tx, Some(thread_id.to_owned()), next_start);
            continue;
        }

        // If the model emitted tool calls, execute the full tool batch (with approval pausing,
        // permit binding, hooks, blob spilling, and guaranteed paired `NodeRole::Tool` commits)
        // BEFORE checking queued steering so we never split `tool_use` / `tool_result`.
        if !pending_tool_calls.is_empty()
            && let Some(asst_id) = committed_assistant_id.as_deref()
        {
            let batch_sig: String = pending_tool_calls
                .iter()
                .map(|c| format!("{}:{}", c.name, c.arguments_json.trim()))
                .collect::<Vec<_>>()
                .join("|");
            if last_tool_batch_sig.as_deref() == Some(batch_sig.as_str()) {
                repeated_tool_batch_count = repeated_tool_batch_count.saturating_add(1);
            } else {
                last_tool_batch_sig = Some(batch_sig);
                repeated_tool_batch_count = 1;
            }
            if repeated_tool_batch_count >= 4 {
                failed_key = Some(DiagnosticKey::InternalError.as_key().to_owned());
                emit_logged(
                    storage,
                    events_tx,
                    Some(thread_id.to_owned()),
                    EngineEvent::DiagnosticRaised {
                        key: DiagnosticKey::InternalError,
                        detail_code: Some("tool_loop_breaker".to_owned()),
                    },
                );
                break;
            }
            let meter = crate::tool_batch::format_turn_meter(
                step_index.saturating_add(1),
                last_ctx_tokens.max(estimated_input_tokens),
                ctx_window,
                cum_in_tokens,
                cum_cached_tokens,
                cum_out_tokens,
                total_cost,
                !is_local && any_cost_known,
                run_started.elapsed().as_secs(),
            );
            let batch = crate::agent_tools::execute_tool_batch(
                storage,
                services,
                events_tx,
                cancel_flag,
                &tool_catalog,
                thread_id,
                run_id,
                asst_id,
                &mut run_step_seq,
                &pending_tool_calls,
                &crate::delegate::HelperContext {
                    provider,
                    keys,
                    model,
                    cancel_flag,
                },
                &run_policy,
                Some(&meter),
            )
            .await;
            current_parent_id = batch.last_node_id;
            cancelled |= batch.cancelled;
            if batch.any_succeeded {
                consecutive_tool_failures = 0;
            } else if batch.all_failed {
                consecutive_tool_failures = consecutive_tool_failures.saturating_add(1);
            }
            if cancelled
                || batch.waiting_for_user
                || (max_steps > 0 && step_index >= max_steps)
                || consecutive_tool_failures >= crate::agent_tools::MAX_CONSECUTIVE_TOOL_FAILURES
            {
                if consecutive_tool_failures >= crate::agent_tools::MAX_CONSECUTIVE_TOOL_FAILURES {
                    failed_key = Some(DiagnosticKey::InternalError.as_key().to_owned());
                    emit(
                        events_tx,
                        EngineEvent::DiagnosticRaised {
                            key: DiagnosticKey::InternalError,
                            detail_code: Some("tool_failure_breaker".to_owned()),
                        },
                    );
                } else if !cancelled
                    && !batch.waiting_for_user
                    && max_steps > 0
                    && step_index >= max_steps
                {
                    // Tools ran but no step is left for the model to use their results.
                    failed_key = Some(DiagnosticKey::RunStepLimitReached.as_key().to_owned());
                    let ev = EngineEvent::DiagnosticRaised {
                        key: DiagnosticKey::RunStepLimitReached,
                        detail_code: Some(format!("max_steps={max_steps}")),
                    };
                    emit_logged(storage, events_tx, Some(thread_id.to_owned()), ev);
                }
                break;
            }
            step_index = step_index.saturating_add(1);
            current_stream_node_id = Uuid::now_v7().to_string();
            emit_logged(
                storage,
                events_tx,
                Some(thread_id.to_owned()),
                EngineEvent::RunStarted {
                    thread_id: thread_id.to_owned(),
                    node_id: current_stream_node_id.clone(),
                },
            );
            note_write(
                "agent_run_update",
                storage.update_agent_run(
                    run_id.to_owned(),
                    AgentRunUpdate {
                        step_index: Some(step_index),
                        partial_text_buffer: Some(String::new()),
                        cost_micros: Some(total_cost),
                        ..AgentRunUpdate::default()
                    },
                ),
            );
            continue;
        }

        let goal_offered = tool_catalog.canonical_schemas.iter().any(|s| {
            s.get("name").and_then(serde_json::Value::as_str) == Some(crate::goal::GOAL_COMPLETE)
        });
        let leaf_id = committed_assistant_id.unwrap_or_else(|| current_parent_id.clone());
        let (steering_next, wait_cancelled) = crate::reactive_wakeup::resolve_turn_continuation(
            storage,
            services,
            events_tx,
            cancel_flag,
            thread_id,
            run_id,
            leaf_id,
            &mut step_index,
            total_cost,
            &mut reactive_wakeups,
            goal_offered,
            abnormal_stop,
            persistent_mode,
        )
        .await;
        if wait_cancelled {
            cancelled = true;
            break;
        }
        match steering_next {
            Steering::Continue {
                parent_id,
                stream_node_id,
            } => {
                current_parent_id = parent_id;
                current_stream_node_id = stream_node_id;
            }
            Steering::Done => break,
            Steering::Failed(key) => {
                failed_key = key;
                break;
            }
        }
    }

    // Preserve any accumulated partial text/thinking if a continuation hop exited via error/cancel.
    if let Some(mut partial) = accumulated_res.take()
        && (!partial.full_text.trim().is_empty() || !partial.thinking_text.trim().is_empty())
    {
        partial.interrupted = true;
        let origin = crate::replay_policy::TurnOriginMeta {
            dialect: provider.dialect,
            provider_id: provider.id.clone(),
            model_id: model.to_owned(),
            system_hash: String::new(),
            tools_hash: String::new(),
        };
        let mut commit_fail = None;
        let _saved = crate::run_commit::commit_assistant_reply(
            &crate::run_commit::AssistantCommitArgs {
                storage,
                services,
                events_tx,
                thread_id,
                run_id,
                parent_id: &current_parent_id,
                provider,
                model,
                request_id: &format!("{run_id}:llm:{step_index}:partial"),
                origin,
                store_enabled: false,
                elapsed_ms: i64::try_from(run_started.elapsed().as_millis()).unwrap_or(i64::MAX),
                cost_known: any_cost_known,
            },
            &mut partial,
            &mut commit_fail,
        );
        if failed_key.is_none() {
            failed_key = commit_fail;
        }
    }

    services.host_actions.clear_run(run_id);
    if !cancelled {
        crate::agent_approvals::run_end_hooks_for_thread(
            storage,
            events_tx,
            thread_id,
            last_workspace_root,
            failed_key.is_some(),
        )
        .await;
    }
    let disposition =
        crate::continuation::RunDisposition::classify(cancelled, failed_key, incomplete_reason);
    finish_run(
        storage,
        events_tx,
        thread_id,
        run_id,
        &disposition,
        step_index,
        total_cost,
    );
    (current_stream_node_id, cancelled)
}
