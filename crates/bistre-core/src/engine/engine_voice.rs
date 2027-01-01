//! Voice, TTS, live voice session, and desktop dictation methods on `InProcessEngine`.

use std::sync::Arc;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, LocalSttStatus};

use crate::InProcessEngine;
use crate::engine::execution_target::{
    hydrate_provider_with_vault, hydrated_providers_with, load_key_ring_from_vault,
};
use crate::live_voice::LiveVoiceSessionConfig;
use crate::media::local_stt::LocalSttError;
use crate::media::media_gen_http::MediaHttpConfig;
use crate::media::stt_billing::{
    SttReservation, reserve_live_voice_billing, reserve_tts_billing, resolve_dictation_provider,
};
use crate::media_fallback::{
    PreparedStt, transcribe_local_ephemeral_wav, transcribe_prepared_ephemeral_wav,
};
use crate::off_worker::blocking;
use crate::provider_prefs::load_default_models;
use crate::voice::{SpeechOptions, settle_tts_cost_micros, synthesize_speech_with_privacy};

impl InProcessEngine {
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
        let (storage, vault, pid) = (
            Arc::clone(&self.storage),
            self.vault(),
            provider_id.to_owned(),
        );
        let (hydrated, adv, keys) = blocking(move || {
            let raw = storage
                .get_provider(&pid)?
                .ok_or_else(|| BistreError::new(DiagnosticKey::StorageNotFound))?;
            let hydrated = hydrate_provider_with_vault(&vault, raw);
            let adv = crate::provider_prefs::load_provider_advanced(&storage, &pid);
            let keys = load_key_ring_from_vault(&vault, &pid)?;
            Ok((hydrated, adv, keys))
        })
        .await?;
        let profile = adv.speaking(&hydrated);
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
        let catalog_voice = self
            .pricing()
            .snapshot()
            .voice(model_id)
            .map(ToOwned::to_owned);
        let voice_name = voice_name
            .filter(|v| !v.trim().is_empty())
            .or(catalog_voice.as_deref());
        let (storage, prof_c, pid, mid, text_c, rates_c) = (
            Arc::clone(&self.storage),
            profile.clone(),
            provider_id.to_owned(),
            model_id.to_owned(),
            text.to_owned(),
            rates.clone(),
        );
        let (reservation, opts) = blocking(move || {
            let reservation =
                reserve_tts_billing(&storage, &prof_c, &mid, rates_c.as_ref(), &text_c)?;
            let opts = SpeechOptions::for_engine(&storage, &pid, None)?;
            Ok((reservation, opts))
        })
        .await?;
        let opts = SpeechOptions {
            voice: voice_name,
            require_pcm_wav: true,
            ..opts
        };
        let http = self.http_client()?;
        let audio =
            synthesize_speech_with_privacy(&http, &profile, &keys, model_id, text, &opts).await?;
        if let Some((reservation, fallback_est)) = reservation {
            let (cost, in_units, out_tokens) = rates
                .as_ref()
                .and_then(|r| settle_tts_cost_micros(profile.dialect, r, text, &audio))
                .unwrap_or((fallback_est, 0, 0));
            blocking(move || {
                reservation.settle(
                    cost,
                    in_units,
                    out_tokens,
                    bistre_protocol::WalletLedgerStatus::Estimated,
                )
            })
            .await?;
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
        let (storage, prof_c, pid, mid, sys_c) = (
            Arc::clone(&self.storage),
            profile.clone(),
            provider_id.to_owned(),
            model_id.to_owned(),
            system_prompt.clone(),
        );
        let (overrides, billing) = blocking(move || {
            let overrides = crate::provider_prefs::load_provider_overrides(&storage, &pid)?;
            let billing = reserve_live_voice_billing(&storage, &prof_c, &mid, rates, &sys_c)?;
            Ok((overrides, billing))
        })
        .await?;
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

    /// Returns current offline local STT model status, progress, disk usage, and loaded worker.
    pub(crate) async fn local_stt_status_inner(&self) -> BistreResult<LocalSttStatus> {
        let local_stt = Arc::clone(self.local_stt());
        blocking(move || Ok(local_stt.status())).await
    }

    /// Starts an asynchronous download for a curated local STT model (and its runtime if needed).
    pub(crate) async fn local_stt_download_model_inner(
        &self,
        model_id: String,
    ) -> BistreResult<LocalSttStatus> {
        let local_stt = Arc::clone(self.local_stt());
        blocking(move || {
            local_stt
                .spawn_download_model(model_id.trim())
                .map_err(LocalSttError::into_bistre_error)
        })
        .await
    }

    /// Cancels an active download for `model_id` and returns the refreshed local STT status.
    pub(crate) async fn local_stt_cancel_download_inner(
        &self,
        model_id: String,
    ) -> BistreResult<LocalSttStatus> {
        let local_stt = Arc::clone(self.local_stt());
        let cancelled = local_stt.cancel_download(model_id.trim());
        tracing::debug!(model_id = %model_id, cancelled, "local STT cancel download requested");
        blocking(move || Ok(local_stt.status())).await
    }

    /// Selects the active local STT model ID and persists it to `AppSettings.local_stt_model_id`.
    pub(crate) async fn local_stt_select_model_inner(
        &self,
        model_id: String,
    ) -> BistreResult<LocalSttStatus> {
        let clean = model_id.trim().to_owned();
        let local_stt = Arc::clone(self.local_stt());
        local_stt
            .select_model(&clean)
            .map_err(LocalSttError::into_bistre_error)?;
        let storage = Arc::clone(&self.storage);
        blocking(move || {
            let mut settings = storage.load_settings()?;
            settings.local_stt_model_id = clean;
            storage.save_settings(settings)?;
            Ok(local_stt.status())
        })
        .await
    }

    /// Removes a downloaded local STT model from disk and unloads it if currently active.
    pub(crate) async fn local_stt_remove_model_inner(
        &self,
        model_id: String,
    ) -> BistreResult<LocalSttStatus> {
        let local_stt = Arc::clone(self.local_stt());
        local_stt
            .remove_model(model_id.trim())
            .await
            .map_err(LocalSttError::into_bistre_error)?;
        blocking(move || Ok(local_stt.status())).await
    }

    /// Unloads any active local STT worker process to reclaim RAM immediately.
    pub(crate) async fn local_stt_unload_inner(&self) -> BistreResult<LocalSttStatus> {
        let local_stt = Arc::clone(self.local_stt());
        local_stt.unload().await;
        blocking(move || Ok(local_stt.status())).await
    }

    /// Transcribes a desktop dictation WAV clip through the explicitly configured external STT
    /// provider when set, or through the offline `LocalSttManager` when a local model is installed
    /// (falling back to discovered audio-capable providers, or returning
    /// `local_stt_model_not_installed` on desktop when neither is configured).
    pub(crate) async fn transcribe_dictation_audio_inner(
        &self,
        wav_bytes: Vec<u8>,
    ) -> BistreResult<String> {
        let len = u64::try_from(wav_bytes.len()).unwrap_or(u64::MAX);
        if wav_bytes.is_empty() {
            return Err(crate::tool_spill::err_invalid("dictation_empty"));
        }
        if len > crate::attachments::MAX_ATTACHMENT_BYTES {
            return Err(crate::tool_spill::err_invalid("dictation_invalid_wav"));
        }
        let storage_for_pref = Arc::clone(&self.storage);
        let explicit_external = blocking(move || {
            let defaults = load_default_models(&storage_for_pref);
            Ok(!defaults.stt_provider_id.trim().is_empty())
        })
        .await?;

        if !explicit_external {
            let local_stt = Arc::clone(self.local_stt());
            let installed_id =
                blocking(move || Ok(local_stt.installed_selected_or_any_model_id())).await?;
            if let Some(model_id) = installed_id {
                return transcribe_local_ephemeral_wav(self.local_stt(), Some(model_id), wav_bytes)
                    .await;
            }
        }

        let duration_ms =
            crate::media::pcm_audio::estimate_audio_duration_ms("audio/wav", &wav_bytes);
        let (storage, vault, snap) = (
            Arc::clone(&self.storage),
            self.vault(),
            self.pricing().snapshot(),
        );
        let (stt, reservation) = blocking(move || {
            let profiles = hydrated_providers_with(&storage, &vault)?;
            let (chosen, model) = match resolve_dictation_provider(&storage, &profiles, &snap) {
                Ok(pair) => pair,
                Err(err)
                    if !explicit_external
                        && err.key == DiagnosticKey::ProviderNotConfigured
                        && cfg!(all(not(target_os = "android"), feature = "desktop-host")) =>
                {
                    return Err(BistreError::with_detail(
                        DiagnosticKey::ProviderModelRequired,
                        "local_stt_model_not_installed",
                    ));
                }
                Err(err) => return Err(err),
            };
            let clean_model = model.trim();
            if clean_model.is_empty() {
                return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
            }
            let keys = load_key_ring_from_vault(&vault, &chosen.id)?;
            if keys.is_empty() && chosen.requires_api_key() {
                return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
            }
            let cfg = MediaHttpConfig::load(&storage, &chosen)?;
            let rates = snap.lookup(&crate::registry::CatalogScope::of(&chosen), clean_model);
            let reservation = SttReservation::reserve_for_duration(
                &storage,
                &chosen,
                clean_model,
                rates,
                duration_ms,
            )?;
            let stt = PreparedStt {
                provider: chosen,
                keys,
                model: clean_model.to_owned(),
                cfg,
            };
            Ok((stt, reservation))
        })
        .await?;
        let http = self.http_client()?;
        transcribe_prepared_ephemeral_wav(&http, &stt, reservation, &wav_bytes).await
    }
}

#[cfg(all(test, not(target_os = "android"), feature = "desktop-host"))]
mod local_stt_voice_tests {
    use super::*;

    #[tokio::test]
    async fn local_stt_select_persists_dictation_guides_when_uninstalled()
    -> Result<(), Box<dyn std::error::Error>> {
        let dir = tempfile::tempdir()?;
        let engine = InProcessEngine::open_for_test(
            dir.path(),
            bistre_platform::http_clients::provider_client()?,
        )?;
        let initial = engine.local_stt_status_inner().await?;
        assert_eq!(initial.selected_model_id, "whisper-base");
        assert_eq!(initial.models.len(), 3);

        let updated = engine
            .local_stt_select_model_inner("whisper-small-q5".to_owned())
            .await?;
        assert_eq!(updated.selected_model_id, "whisper-small-q5");
        let persisted = engine.storage.load_settings()?;
        assert_eq!(persisted.local_stt_model_id, "whisper-small-q5");

        // Minimal valid-length non-empty payload triggers desktop routing check when no
        // external STT provider or downloaded local model is present.
        let Err(err) = engine.transcribe_dictation_audio_inner(vec![0u8; 64]).await else {
            return Err("expected local_stt_model_not_installed".into());
        };
        assert_eq!(err.key, DiagnosticKey::ProviderModelRequired);
        assert_eq!(
            err.detail_code.as_deref(),
            Some("local_stt_model_not_installed")
        );
        Ok(())
    }
}
