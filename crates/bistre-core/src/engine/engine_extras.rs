//! Extended `InProcessEngine` use cases (multi-key reveal, catalog lookup, multimodal attachments,
//! immediate steering, storage file manager, export/import, and live voice/TTS).

use std::{
    path::Path,
    sync::{Arc, atomic::Ordering},
};

use bistre_protocol::{
    AppSettings, AttachmentInput, BistreError, BistreResult, DiagnosticKey, EngineEvent,
    NodeRecord, NodeRole, StorageFileEntry,
};

use crate::media::stt_billing::{
    reserve_live_voice_billing, reserve_tts_billing, resolve_dictation_provider,
};
use crate::{
    events::{emit, note_write},
    live_voice::LiveVoiceSessionConfig,
};
use crate::{
    media_fallback::transcribe_ephemeral_wav,
    off_worker::blocking,
    voice::{SpeechOptions, settle_tts_cost_micros, synthesize_speech_with_privacy},
    {BoxFuture, InProcessEngine, attachments, storage_files},
};

impl InProcessEngine {
    pub(crate) fn get_provider_api_keys_inner(
        &self,
        provider_id: &str,
    ) -> BistreResult<Vec<String>> {
        let ring = self.load_key_ring(provider_id)?;
        Ok(ring.all_keys())
    }

    pub(crate) fn enqueue_steering_inner(
        &self,
        thread_id: &str,
        content: &str,
        lane: bistre_protocol::SteeringLane,
        attachment_inputs: &[AttachmentInput],
        context_items: &[bistre_protocol::ResolvedContextItem],
    ) -> BistreResult<bistre_protocol::SteeringMessage> {
        let trimmed = content.trim();
        if trimmed.is_empty() && attachment_inputs.is_empty() {
            return Err(crate::tool_spill::err_invalid("empty_steering_message"));
        }
        let mut stored_attachments = Vec::with_capacity(attachment_inputs.len());
        for input in attachment_inputs {
            stored_attachments.push(attachments::ingest_attachment(&self.data_dir, input)?);
        }
        let sanitized_ctx = sanitize_context_attachments(context_items);
        let attachments_json =
            crate::turn_context::encode_steering_payload(&stored_attachments, &sanitized_ctx);
        let run_id = self
            .storage
            .list_agent_runs(Some(thread_id), true, 1)?
            .into_iter()
            .next()
            .map(|r| r.id);
        let msg = self.storage.enqueue_steering_message(
            thread_id.to_owned(),
            run_id,
            trimmed,
            attachments_json,
            lane,
        )?;
        self.emit_steering_queue_changed(thread_id, lane == bistre_protocol::SteeringLane::Steer)?;
        Ok(msg)
    }

    pub(crate) fn send_with_attachments_and_context_inner(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        user_content: &str,
        attachment_inputs: &[AttachmentInput],
        context_items: &[bistre_protocol::ResolvedContextItem],
    ) -> BistreResult<NodeRecord> {
        let trimmed = user_content.trim();
        if trimmed.is_empty() && attachment_inputs.is_empty() {
            return Err(crate::tool_spill::err_invalid("empty_prompt"));
        }
        let mut stored_attachments = Vec::with_capacity(attachment_inputs.len());
        for input in attachment_inputs {
            stored_attachments.push(attachments::ingest_attachment(&self.data_dir, input)?);
        }
        let sanitized_ctx = sanitize_context_attachments(context_items);
        self.send_with_stored_attachments_and_context_inner(
            thread_id,
            parent_id,
            trimmed,
            &stored_attachments,
            &sanitized_ctx,
            crate::agent::RunApprovalPolicy::INTERACTIVE,
        )
    }

    pub(crate) fn send_with_stored_attachments_inner(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        trimmed_content: &str,
        stored_attachments: &[bistre_protocol::StoredAttachment],
        origin: crate::agent::RunApprovalPolicy,
    ) -> BistreResult<NodeRecord> {
        self.send_with_stored_attachments_and_context_inner(
            thread_id,
            parent_id,
            trimmed_content,
            stored_attachments,
            &[],
            origin,
        )
    }

    fn send_with_stored_attachments_and_context_inner(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        trimmed_content: &str,
        stored_attachments: &[bistre_protocol::StoredAttachment],
        context_attachments: &[bistre_protocol::ResolvedContextItem],
        origin: crate::agent::RunApprovalPolicy,
    ) -> BistreResult<NodeRecord> {
        let trimmed = trimmed_content.trim().to_owned();
        if trimmed.is_empty() && stored_attachments.is_empty() {
            return Err(crate::tool_spill::err_invalid("empty_prompt"));
        }
        let turn = self.prepare_thread_turn(&thread_id, (None, None))?;

        let meta_json = Some(build_user_turn_meta(
            stored_attachments,
            context_attachments,
        ));

        let effective_text = if trimmed.is_empty() {
            crate::turn_context::fallback_attachment_text(stored_attachments)
        } else {
            trimmed
        };

        let user_node = self.storage.append_node(
            thread_id.clone(),
            parent_id,
            NodeRole::User,
            effective_text,
            meta_json,
        )?;
        emit(
            &self.events_tx,
            EngineEvent::NodeCommitted {
                node: user_node.clone(),
            },
        );
        note_write(
            "draft_clear",
            self.storage.save_draft(thread_id, String::new()),
        );
        self.spawn_prepared_stream(turn, user_node.id.clone(), origin)?;
        Ok(user_node)
    }

    super::engine_impl::async_methods! {
        self.reset_user_settings() -> AppSettings => { let (storage, data_dir) = (Arc::clone(&self.storage), self.data_dir.clone()); let reset = blocking(move || storage_files::reset_user_settings(&storage, &data_dir)).await?; self.revoke_approvals(); Ok(reset) };
        self.list_storage_files() -> Vec<StorageFileEntry> => { let data_dir = self.data_dir.clone(); blocking(move || Ok(storage_files::list_storage_files(&data_dir))).await };
        self.delete_storage_file(rel_path: String) -> bool => { let data_dir = self.data_dir.clone(); blocking(move || storage_files::delete_storage_file(&data_dir, &rel_path)).await };
        self.clean_unused_storage_files() -> u64 => {
            if self.active_runs.load(Ordering::SeqCst) > 0 {
                return Err(crate::tool_spill::err_running("storage_gc_active_runs"));
            }
            let Ok(maint) = Arc::clone(&self.maintenance_lock).try_lock_owned() else {
                return Err(crate::tool_spill::err_running("storage_gc_maintenance_busy"));
            };
            let permit = self.try_acquire_maintenance_read("storage_gc_store_swap_in_progress")?;
            let (data_dir, storage) = (self.data_dir.clone(), Arc::clone(&self.storage));
            blocking(move || {
                let (_maint, _permit) = (maint, permit);
                storage_files::clean_unused_storage_files(&data_dir, &storage)
            })
            .await
        };
    }

    pub(crate) fn require_hydrated_provider(
        &self,
        provider_id: &str,
    ) -> BistreResult<bistre_protocol::ProviderProfile> {
        let raw = self
            .storage
            .get_provider(provider_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        Ok(self.hydrate_provider(raw))
    }

    async fn resolve_provider_with_rates(
        &self,
        provider_id: &str,
        model_id: &str,
    ) -> BistreResult<(
        bistre_protocol::ProviderProfile,
        crate::provider_prefs::ProviderAdvancedPrefs,
        crate::credentials::KeyRing,
        Option<crate::registry::ModelRates>,
    )> {
        let hydrated = self.require_hydrated_provider(provider_id)?;
        let adv = crate::provider_prefs::load_provider_advanced(&self.storage, provider_id);
        let profile = adv.speaking(&hydrated);
        let keys = self.load_key_ring(provider_id)?;
        let raw_rates = self
            .pricing()
            .rates_for(&crate::registry::CatalogScope::of(&hydrated), model_id)
            .await;
        let rates = adv.resolve_rates(model_id, raw_rates);
        Ok((profile, adv, keys, rates))
    }

    pub(crate) async fn synthesize_speech_inner(
        &self,
        provider_id: &str,
        model_id: &str,
        text: &str,
        voice_name: Option<&str>,
    ) -> BistreResult<Vec<u8>> {
        let (profile, _adv, keys, rates) = self
            .resolve_provider_with_rates(provider_id, model_id)
            .await?;
        let reservation =
            reserve_tts_billing(&self.storage, &profile, model_id, rates.as_ref(), text)?;
        let catalog_voice = self
            .pricing()
            .snapshot()
            .voice(model_id)
            .map(ToOwned::to_owned);
        let voice_name = voice_name
            .filter(|v| !v.trim().is_empty())
            .or(catalog_voice.as_deref());
        let mut opts = SpeechOptions::for_engine(&self.storage, provider_id, voice_name)?;
        opts.require_pcm_wav = true;
        let http = self.http_client()?;
        let audio =
            synthesize_speech_with_privacy(&http, &profile, &keys, model_id, text, &opts).await?;
        if let Some((reservation, fallback_est)) = reservation {
            let (cost, in_units, out_tokens) = rates
                .as_ref()
                .and_then(|r| settle_tts_cost_micros(profile.dialect, r, text, &audio))
                .unwrap_or((fallback_est, 0, 0));
            reservation.settle(cost, in_units, out_tokens, "estimated".to_owned())?;
        }
        Ok(audio)
    }

    pub(crate) async fn start_live_voice_session_inner(
        &self,
        provider_id: &str,
        model_id: &str,
        voice_name: String,
        system_prompt: String,
    ) -> BistreResult<String> {
        let (profile, adv, keys, rates) = self
            .resolve_provider_with_rates(provider_id, model_id)
            .await?;
        let overrides = crate::provider_prefs::load_provider_overrides(&self.storage, provider_id)?;
        let billing =
            reserve_live_voice_billing(&self.storage, &profile, model_id, rates, &system_prompt)?;
        self.live_voice().start_session(
            LiveVoiceSessionConfig {
                provider: profile,
                keys,
                model: model_id.to_owned(),
                voice: voice_name,
                system_prompt,
                auth_mode: adv.auth_mode,
                extra_headers: overrides.headers,
                allow_insecure_http: adv.allow_insecure_http,
                billing,
            },
            self.events_tx.clone(),
        )
    }

    /// The workspace's hooks, their digest, and whether exactly this file is approved.
    pub(crate) fn workspace_hooks_status_inner(
        &self,
        workspace_root: String,
    ) -> crate::off_worker::OffWorkerFuture<Option<crate::hooks::WorkspaceHooksStatus>> {
        crate::off_worker::off_worker(&self.storage, move |storage| {
            let root = Path::new(&workspace_root);
            let Some(file) = crate::hooks::load_workspace_hooks(root)? else {
                return Ok(None);
            };
            let approved = storage.get_kv_meta(&crate::hooks::hooks_approval_key(root))?;
            Ok(Some(crate::hooks::WorkspaceHooksStatus {
                approved: approved.as_deref() == Some(file.digest.as_str()),
                hooks: file.hooks,
                digest: file.digest,
            }))
        })
    }

    /// Approves the hooks file the user reviewed; a file changed since is refused.
    pub(crate) fn approve_workspace_hooks_inner(
        &self,
        workspace_root: String,
        digest: String,
    ) -> crate::off_worker::OffWorkerFuture<()> {
        crate::off_worker::off_worker(&self.storage, move |storage| {
            let root = Path::new(&workspace_root);
            let current = crate::hooks::load_workspace_hooks(root)?.map(|f| f.digest);
            if current.as_deref() != Some(digest.as_str()) {
                return Err(crate::tool_spill::err_invalid("hooks_changed"));
            }
            storage.set_kv_meta(crate::hooks::hooks_approval_key(root), digest)
        })
    }

    /// Validates and saves a provider's custom headers and body, bound to its origin.
    pub(crate) fn save_provider_overrides_inner(
        &self,
        provider_id: &str,
        headers_json: &str,
        body_json: &str,
    ) -> BistreResult<()> {
        let provider = self.require_hydrated_provider(provider_id)?;
        let res = crate::provider_prefs::save_provider_overrides(
            &self.storage,
            provider_id,
            &provider.base_url,
            headers_json,
            body_json,
        );
        if res.is_ok() {
            self.exact_token_cache.invalidate_provider(provider_id);
        }
        res
    }

    /// Transcribes a desktop dictation WAV clip through the configured or discovered STT provider
    /// (`OpenAI` `/audio/transcriptions` or Gemini audio), with `KeyRing` rotation and Wallet Shield
    /// audio-duration billing, zero disk cache.
    pub(crate) async fn transcribe_dictation_audio_inner(
        &self,
        wav_bytes: Vec<u8>,
    ) -> BistreResult<String> {
        if wav_bytes.is_empty() {
            return Err(crate::tool_spill::err_invalid("dictation_empty"));
        }
        let profiles = self.hydrated_providers()?;
        let snap = self.pricing().snapshot();
        let (chosen, model) = resolve_dictation_provider(&self.storage, &profiles, &snap)?;
        let keys = self.load_key_ring(&chosen.id)?;
        let rates = self
            .pricing()
            .rates_for(&crate::registry::CatalogScope::of(&chosen), &model)
            .await;
        let http = self.http_client()?;
        transcribe_ephemeral_wav(
            &self.storage,
            &http,
            &chosen,
            &keys,
            &model,
            rates,
            &wav_bytes,
        )
        .await
    }

    /// Returns a monotonic history revision for `thread_id`.
    pub(crate) fn thread_history_rev_inner(&self, thread_id: &str) -> BistreResult<i64> {
        self.storage.thread_history_rev(thread_id)
    }

    pub(crate) async fn shutdown_inner(&self) -> BistreResult<()> {
        const RUN_DRAIN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
        self.shutdown_inner_with_timeouts(RUN_DRAIN_TIMEOUT, None)
            .await
    }
}

fn sanitize_context_attachments(
    items: &[bistre_protocol::ResolvedContextItem],
) -> Vec<bistre_protocol::ResolvedContextItem> {
    const MAX_ITEM_BYTES: usize = crate::context::resolvers::MAX_RESOLVED_BYTES + 1024;
    let mut out = Vec::new();
    for item in items
        .iter()
        .take(crate::context::resolvers::MAX_MENTIONS_PER_CALL)
    {
        let content = item.content.trim();
        if !item.ok || content.is_empty() {
            continue;
        }
        let clipped = if content.len() > MAX_ITEM_BYTES {
            let end = content.floor_char_boundary(MAX_ITEM_BYTES);
            content.get(..end).unwrap_or("").to_owned()
        } else {
            content.to_owned()
        };
        out.push(bistre_protocol::ResolvedContextItem {
            kind: item.kind,
            target: item.target.trim().to_owned(),
            label: item.label.trim().to_owned(),
            content: clipped,
            truncated: item.truncated || content.len() > MAX_ITEM_BYTES,
            ok: true,
            error_detail: None,
        });
    }
    out
}

fn build_user_turn_meta(
    stored_attachments: &[bistre_protocol::StoredAttachment],
    context_attachments: &[bistre_protocol::ResolvedContextItem],
) -> String {
    if stored_attachments.is_empty() && context_attachments.is_empty() {
        return crate::goal::human_turn_meta();
    }
    let mut map = serde_json::Map::new();
    map.insert(
        crate::goal::TURN_ORIGIN_KEY.to_owned(),
        serde_json::Value::String(crate::goal::ORIGIN_HUMAN.to_owned()),
    );
    if !stored_attachments.is_empty()
        && let Ok(val) = bistre_protocol::to_json_value(&stored_attachments)
    {
        map.insert("attachments".to_owned(), val);
    }
    if !context_attachments.is_empty()
        && let Ok(val) = bistre_protocol::to_json_value(&context_attachments)
    {
        map.insert("context_attachments".to_owned(), val);
    }
    serde_json::Value::Object(map).to_string()
}
