//! Extended `InProcessEngine` use cases (multi-key reveal, catalog lookup, multimodal attachments,
//! immediate steering, storage file manager, export/import, and live voice/TTS).

use std::path::Path;

use bistre_protocol::{
    AppSettings, AttachmentInput, BistreError, BistreResult, DiagnosticKey, EngineEvent,
    ModelCatalogInfo, NodeRecord, NodeRole, StorageFileEntry, lock_or_recover,
};

use crate::events::{emit, note_write};
use crate::live_voice::LiveVoiceSessionConfig;
use crate::media::stt_billing::{
    reserve_live_voice_billing, reserve_tts_billing, resolve_dictation_provider,
};
use crate::media_fallback::transcribe_ephemeral_wav;
use crate::voice::{SpeechOptions, settle_tts_cost_micros, synthesize_speech_with_privacy};
use crate::{InProcessEngine, attachments, providers, storage_files};

/// `unpriced_allowed` key for "Allow once" on read aloud and live voice, which are not chat runs.
pub(crate) const MEDIA_ALLOWANCE: &str = "media";

impl InProcessEngine {
    pub(crate) fn get_provider_api_keys_inner(
        &self,
        provider_id: &str,
    ) -> BistreResult<Vec<String>> {
        let ring = self.load_key_ring(provider_id)?;
        Ok(ring.all_keys())
    }

    /// The catalog's entry for `model_id` as `provider_id` serves it.
    pub(crate) async fn lookup_model_catalog_info_inner(
        &self,
        provider_id: &str,
        model_id: &str,
    ) -> BistreResult<Option<ModelCatalogInfo>> {
        let clean = model_id.trim();
        if clean.is_empty() {
            return Ok(None);
        }
        let scope = self.catalog_scope(provider_id)?;
        let adv = crate::provider_prefs::load_provider_advanced(&self.storage, provider_id);
        let raw_rates = self.pricing.rates_for(&scope, clean).await;
        let rates = adv.resolve_rates(clean, raw_rates);
        let out_override = adv.output_modalities(clean, rates.clone());
        let snap = self.pricing.snapshot();
        let extras = snap.extras(clean).cloned().unwrap_or_default();
        let default_voice = snap.voice(clean).map(ToOwned::to_owned);
        if rates.is_none() && out_override.is_none() {
            return Ok(None);
        }
        let has_rates = rates.is_some();
        let r = rates.unwrap_or_default();
        let out = out_override.or(r.output_modalities);
        let writes_text = out.is_none_or(|m| m.contains(crate::registry::Modality::Text));
        let writes_images = out.is_some_and(|m| m.contains(crate::registry::Modality::Image));
        let writes_video = out.is_some_and(|m| m.contains(crate::registry::Modality::Video));
        let writes_audio = out.is_some_and(|m| m.contains(crate::registry::Modality::Audio));
        // A model that writes no text has no token prices to fill in.
        Ok(Some(ModelCatalogInfo {
            context_window: has_rates.then_some(r.context_tokens).flatten(),
            max_output_tokens: has_rates.then_some(r.max_output_tokens).flatten(),
            input_per_mtok_micros: (has_rates && writes_text).then_some(r.input_per_mtok),
            output_per_mtok_micros: (has_rates && writes_text).then_some(r.output_per_mtok),
            cached_input_per_mtok_micros: has_rates.then_some(r.cached_input_per_mtok).flatten(),
            cache_write_per_mtok_micros: has_rates.then_some(r.cache_write_per_mtok).flatten(),
            cache_write_1h_per_mtok_micros: has_rates
                .then_some(r.cache_write_1h_per_mtok)
                .flatten(),
            reasoning: has_rates.then_some(r.reasoning).flatten(),
            effort_levels: r.effort_levels.map_or_else(Vec::new, |set| {
                set.levels().map(|l| l.as_str().to_owned()).collect()
            }),
            writes_text,
            writes_images,
            writes_video,
            writes_audio,
            default_voice,
            aspect_ratios: extras.aspect_ratios,
            resolutions: extras.resolutions,
            durations_s: extras.durations_s,
            reads_images: r
                .input_modalities
                .map(|m| m.contains(crate::registry::Modality::Image)),
            reads_audio: r
                .input_modalities
                .map(|m| m.contains(crate::registry::Modality::Audio)),
            reads_video: r
                .input_modalities
                .map(|m| m.contains(crate::registry::Modality::Video)),
            reads_pdf: r
                .input_modalities
                .map(|m| m.contains(crate::registry::Modality::File)),
        }))
    }

    /// The catalog scope of a saved provider; an unknown id is an error.
    pub(crate) fn catalog_scope(
        &self,
        provider_id: &str,
    ) -> BistreResult<crate::registry::CatalogScope> {
        self.storage
            .list_providers()?
            .iter()
            .find(|p| p.id == provider_id)
            .map(crate::registry::CatalogScope::of)
            .ok_or_else(|| {
                BistreError::with_detail(DiagnosticKey::StorageNotFound, "provider_missing")
            })
    }

    pub(crate) fn send_with_attachments_inner(
        &self,
        thread_id: String,
        parent_id: Option<String>,
        user_content: &str,
        attachment_inputs: &[AttachmentInput],
    ) -> BistreResult<NodeRecord> {
        let trimmed = user_content.trim();
        if trimmed.is_empty() && attachment_inputs.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_prompt",
            ));
        }
        let mut stored_attachments = Vec::with_capacity(attachment_inputs.len());
        for input in attachment_inputs {
            stored_attachments.push(attachments::ingest_attachment(&self.data_dir, input)?);
        }
        self.send_with_stored_attachments_inner(
            thread_id,
            parent_id,
            trimmed,
            &stored_attachments,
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
        let trimmed = trimmed_content.trim().to_owned();
        if trimmed.is_empty() && stored_attachments.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_prompt",
            ));
        }
        let settings = self.storage.load_settings()?;
        let thread = self
            .storage
            .get_thread(&thread_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let assistant = self
            .storage
            .list_assistants()?
            .into_iter()
            .find(|a| a.id == thread.assistant_id);
        let (provider, api_key, model, gen_params) =
            self.resolve_execution_target(&settings, &thread, assistant.as_ref())?;
        self.enforce_wallet_shield(&settings, &provider)?;

        let meta_json = if stored_attachments.is_empty() {
            Some(crate::goal::human_turn_meta())
        } else {
            Some(
                serde_json::json!({
                    crate::goal::TURN_ORIGIN_KEY: crate::goal::ORIGIN_HUMAN,
                    "attachments": stored_attachments,
                })
                .to_string(),
            )
        };

        let system_prompt = thread
            .system_prompt_override
            .clone()
            .unwrap_or_else(|| assistant.map_or_default(|a| a.system_prompt));
        let system_prompt = crate::engine_runs::with_user_name(
            system_prompt,
            &settings.user_display_name,
            thread.mode,
        );

        let effective_text = if trimmed.is_empty() {
            stored_attachments
                .iter()
                .map(|a| format!("[Attachment: {} ({})]", a.name, a.mime_type))
                .collect::<Vec<_>>()
                .join("\n")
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
        self.spawn_live_stream(
            &thread,
            user_node.id.clone(),
            provider,
            api_key,
            model,
            system_prompt,
            gen_params,
            settings.provider_stateless_default,
            origin,
        )?;
        Ok(user_node)
    }

    pub(crate) async fn steer_active_run_now_inner(
        &self,
        thread_id: String,
        content: &str,
    ) -> BistreResult<NodeRecord> {
        let clean = content.trim();
        if clean.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "empty_steer",
            ));
        }
        // Cancel and await the current in-flight run so it commits before we read active_head.
        self.stop_previous_run(&thread_id).await;

        // Attach the steering prompt directly at the thread's active head and start streaming now.
        let thread = self
            .storage
            .get_thread(&thread_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let parent_id = thread.active_head_node_id;
        self.send_with_attachments_inner(thread_id, parent_id, clean, &[])
    }

    pub(crate) fn import_threads_json_inner(&self, raw_json: &str) -> BistreResult<u32> {
        storage_files::import_threads_json(&self.storage, raw_json)
    }

    pub(crate) fn export_settings_json_inner(&self) -> BistreResult<String> {
        storage_files::export_settings_json(&self.storage)
    }

    pub(crate) fn import_settings_json_inner(
        &self,
        raw_json: &str,
        allow_loosening: bool,
    ) -> BistreResult<AppSettings> {
        let imported =
            storage_files::import_settings_json(&self.storage, raw_json, allow_loosening)?;
        // Imported trust and tool settings revoke every outstanding permit and chat grant at once.
        self.revoke_approvals();
        Ok(imported)
    }

    pub(crate) fn reset_user_settings_inner(&self) -> BistreResult<AppSettings> {
        let reset = storage_files::reset_user_settings(&self.storage, &self.data_dir)?;
        self.revoke_approvals();
        Ok(reset)
    }

    pub(crate) fn list_storage_files_inner(&self) -> Vec<StorageFileEntry> {
        storage_files::list_storage_files(&self.data_dir)
    }

    pub(crate) fn delete_storage_file_inner(&self, rel_path: &str) -> BistreResult<bool> {
        storage_files::delete_storage_file(&self.data_dir, rel_path)
    }

    pub(crate) fn clean_unused_storage_files_inner(&self) -> BistreResult<u64> {
        storage_files::clean_unused_storage_files(&self.data_dir, &self.storage)
    }

    pub(crate) async fn synthesize_speech_inner(
        &self,
        provider_id: &str,
        model_id: &str,
        text: &str,
        voice_name: Option<&str>,
    ) -> BistreResult<Vec<u8>> {
        let raw = self
            .storage
            .get_provider(provider_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let hydrated = self.hydrate_provider(raw);
        let adv = crate::provider_prefs::load_provider_advanced(&self.storage, provider_id);
        let profile = adv.speaking(&hydrated);
        let keys = self.load_key_ring(provider_id)?;
        let rates = adv.resolve_rates(
            model_id,
            self.pricing
                .rates_for(&crate::registry::CatalogScope::of(&hydrated), model_id)
                .await,
        );
        let reservation = reserve_tts_billing(
            &self.storage,
            &self.unpriced_allowed,
            &profile,
            model_id,
            rates.as_ref(),
            text,
        )?;
        let catalog_voice = self
            .pricing
            .snapshot()
            .voice(model_id)
            .map(ToOwned::to_owned);
        let voice_name = voice_name
            .filter(|v| !v.trim().is_empty())
            .or(catalog_voice.as_deref());
        let opts = SpeechOptions::for_engine(&self.storage, provider_id, voice_name)?;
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
        let raw = self
            .storage
            .get_provider(provider_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let hydrated = self.hydrate_provider(raw);
        let adv = crate::provider_prefs::load_provider_advanced(&self.storage, provider_id);
        let overrides = crate::provider_prefs::load_provider_overrides(&self.storage, provider_id)?;
        let profile = adv.speaking(&hydrated);
        let keys = self.load_key_ring(provider_id)?;
        let rates = adv.resolve_rates(
            model_id,
            self.pricing
                .rates_for(&crate::registry::CatalogScope::of(&hydrated), model_id)
                .await,
        );
        let billing = reserve_live_voice_billing(
            &self.storage,
            &self.unpriced_allowed,
            &profile,
            model_id,
            rates,
            &system_prompt,
        )?;
        self.live_voice.start_session(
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
        root: &Path,
    ) -> BistreResult<Option<crate::hooks::WorkspaceHooksStatus>> {
        let Some(file) = crate::hooks::load_workspace_hooks(root)? else {
            return Ok(None);
        };
        let approved = self
            .storage
            .get_kv_meta(&crate::hooks::hooks_approval_key(root))?;
        Ok(Some(crate::hooks::WorkspaceHooksStatus {
            approved: approved.as_deref() == Some(file.digest.as_str()),
            hooks: file.hooks,
            digest: file.digest,
        }))
    }

    /// Approves the hooks file the user reviewed; a file changed since is refused.
    pub(crate) fn approve_workspace_hooks_inner(
        &self,
        root: &Path,
        digest: &str,
    ) -> BistreResult<()> {
        let current = crate::hooks::load_workspace_hooks(root)?.map(|f| f.digest);
        if current.as_deref() != Some(digest) {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "hooks_changed",
            ));
        }
        self.storage
            .set_kv_meta(crate::hooks::hooks_approval_key(root), digest.to_owned())
    }

    /// Validates and saves a provider's custom headers and body, bound to its origin.
    pub(crate) fn save_provider_overrides_inner(
        &self,
        provider_id: &str,
        headers_json: &str,
        body_json: &str,
    ) -> BistreResult<()> {
        let provider = self
            .storage
            .get_provider(provider_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        crate::provider_prefs::save_provider_overrides(
            &self.storage,
            provider_id,
            &provider.base_url,
            headers_json,
            body_json,
        )
    }

    /// Encodes a provider profile and its advanced settings as an `ai-provider:v1:` share code.
    /// API keys are excluded unless `include_api_key` is explicitly `true`.
    pub(crate) fn export_provider_share_code_inner(
        &self,
        provider_id: &str,
        include_api_key: bool,
    ) -> BistreResult<String> {
        let raw = self
            .storage
            .get_provider(provider_id)?
            .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
        let profile = self.hydrate_provider(raw);
        let adv = crate::provider_prefs::load_provider_advanced(&self.storage, provider_id);
        let key_opt = if include_api_key {
            self.load_key_ring(provider_id)?
                .rotation()
                .first()
                .copied()
                .filter(|k| !k.is_empty())
                .map(str::to_owned)
        } else {
            None
        };
        crate::provider_prefs::export_provider_share_code(&profile, &adv, key_opt.as_deref())
    }

    /// Imports an `ai-provider:v1:` share code as a brand-new provider profile (fresh UUID,
    /// HTTP(S)-validated base URL, advanced settings preserved).
    pub(crate) fn import_provider_share_code_inner(
        &self,
        code: &str,
    ) -> BistreResult<bistre_protocol::ProviderProfile> {
        let payload = crate::provider_prefs::import_provider_share_code(code)?;
        let dialect = bistre_protocol::ProviderDialect::parse(&payload.dialect);
        let created = self.storage.create_provider(
            payload.name.trim(),
            dialect,
            payload.base_url.trim(),
            payload.default_model.trim(),
            "",
            "",
        )?;
        let adv_json = providers::provider_share::adv_json_for_payload(&payload);
        self.storage
            .set_kv_meta(format!("provider.adv:{}", created.id), adv_json)?;
        if let Some(key) = payload
            .api_key
            .as_deref()
            .map(String::as_str)
            .map(str::trim)
            .filter(|k| !k.is_empty())
        {
            let keys = crate::credentials::parse_api_keys(key);
            let clean = crate::credentials::encode_api_keys(&keys);
            if !clean.is_empty() {
                self.vault
                    .put(&Self::vault_key(&created.id), clean.as_bytes())?;
                let hint = crate::credentials::key_hint_for(&keys);
                let _updated = self.storage.update_provider(
                    created.id.clone(),
                    bistre_protocol::ProviderPatch {
                        key_hint: Some(hint),
                        is_enabled: Some(true),
                        ..bistre_protocol::ProviderPatch::default()
                    },
                )?;
            }
        }
        let refreshed = self.storage.get_provider(&created.id)?.unwrap_or(created);
        Ok(self.hydrate_provider(refreshed))
    }

    /// Transcribes a desktop dictation WAV clip through the configured or discovered STT provider
    /// (`OpenAI` `/audio/transcriptions` or Gemini audio), with `KeyRing` rotation and Wallet Shield
    /// audio-duration billing, zero disk cache.
    pub(crate) async fn transcribe_dictation_audio_inner(
        &self,
        wav_bytes: Vec<u8>,
    ) -> BistreResult<String> {
        if wav_bytes.is_empty() {
            return Err(BistreError::with_detail(
                DiagnosticKey::InvalidInput,
                "dictation_empty",
            ));
        }
        let profiles: Vec<bistre_protocol::ProviderProfile> = self
            .storage
            .list_providers()?
            .into_iter()
            .map(|p| self.hydrate_provider(p))
            .collect();
        let snap = self.pricing.snapshot();
        let (chosen, model) = resolve_dictation_provider(&self.storage, &profiles, &snap)?;
        let keys = self.load_key_ring(&chosen.id)?;
        let rates = self
            .pricing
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

    /// A page of `thread_id`'s nodes before `before_node_id`, oldest first (see storage).
    pub(crate) fn list_nodes_window_inner(
        &self,
        thread_id: &str,
        before_node_id: Option<&str>,
        limit: usize,
    ) -> BistreResult<Vec<NodeRecord>> {
        self.storage
            .list_nodes_window(thread_id, before_node_id, limit)
    }

    /// Returns a monotonic history revision for `thread_id`.
    pub(crate) fn thread_history_rev_inner(&self, thread_id: &str) -> BistreResult<i64> {
        self.storage.thread_history_rev(thread_id)
    }

    pub(crate) async fn shutdown_inner(&self) -> BistreResult<()> {
        const RUN_DRAIN_TIMEOUT: std::time::Duration = std::time::Duration::from_secs(5);
        self.live_voice.stop_all();
        self.bg_tasks.kill_all();
        {
            let guard = lock_or_recover(&self.cancellations, "cancellations");
            for flag in guard.values() {
                providers::trigger_cancel(flag);
            }
        }
        for wake in lock_or_recover(&self.wakers, "wakers").values() {
            wake.notify_one();
        }
        let mut runs = std::mem::take(&mut *lock_or_recover(&self.run_tasks, "run_tasks"));
        let drained = tokio::time::timeout(RUN_DRAIN_TIMEOUT, async {
            while runs.join_next().await.is_some() {}
        })
        .await;
        if drained.is_err() {
            tracing::warn!(
                remaining = runs.len(),
                "runs did not stop in time; aborting"
            );
            runs.abort_all();
        }
        crate::mcp_stdio::close_all_stdio_sessions();
        crate::mcp_listen::stop_all();
        self.pricing.stop_sync().await;
        self.storage.shutdown()?;
        Ok(())
    }
}
