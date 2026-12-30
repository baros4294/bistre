//! Voice, TTS, live voice session, and desktop dictation methods on `InProcessEngine`.

use std::sync::Arc;

use bistre_protocol::{BistreError, BistreResult, DiagnosticKey};

use crate::InProcessEngine;
use crate::engine::execution_target::{
    hydrate_provider_with_vault, hydrated_providers_with, load_key_ring_from_vault,
};
use crate::live_voice::LiveVoiceSessionConfig;
use crate::media::media_gen_http::MediaHttpConfig;
use crate::media::stt_billing::{
    SttReservation, reserve_live_voice_billing, reserve_tts_billing, resolve_dictation_provider,
};
use crate::media_fallback::{PreparedStt, transcribe_prepared_ephemeral_wav};
use crate::off_worker::blocking;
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

    /// Transcribes a desktop dictation WAV clip through the configured or discovered STT provider
    /// (`OpenAI` `/audio/transcriptions` or Gemini audio), with `KeyRing` rotation and Wallet Shield
    /// audio-duration billing, zero disk cache.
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
        let duration_ms =
            crate::media::pcm_audio::estimate_audio_duration_ms("audio/wav", &wav_bytes);
        let (storage, vault, snap) = (
            Arc::clone(&self.storage),
            self.vault(),
            self.pricing().snapshot(),
        );
        let (stt, reservation) = blocking(move || {
            let profiles = hydrated_providers_with(&storage, &vault)?;
            let (chosen, model) = resolve_dictation_provider(&storage, &profiles, &snap)?;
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
