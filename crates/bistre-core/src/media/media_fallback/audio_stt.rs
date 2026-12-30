//! Audio STT fallback execution, Wallet Shield reservation/settlement, transcript caching,
//! and ephemeral WAV dictation transcription for `media_fallback.rs`.

use std::path::Path;
use std::sync::Arc;

#[cfg(test)]
use bistre_protocol::{BistreError, DiagnosticKey};
use bistre_protocol::{
    BistreResult, ProviderDialect, ProviderProfile, StoredAttachment, UsageMetrics,
};
use bistre_storage::StorageHandle;
use tokio::sync::Semaphore;

use super::video_extract::cache_dir_for;
#[cfg(test)]
use crate::attachments::MAX_ATTACHMENT_BYTES;
use crate::credentials::KeyRing;
use crate::media::attachment_multipart::read_attachment_bytes_capped;
use crate::media::media_gen_http::MediaHttpConfig;
use crate::media::media_stt_http::{transcribe_gemini_audio, transcribe_openai_audio};
use crate::media::stt_billing::{SttReservation, resolve_stt_model};
use crate::privacy_policy::FallbackPolicy;
use crate::registry::ModelRates;

pub(super) const MAX_TRANSCRIPT_BYTES: usize = 64 * 1024;

pub(crate) struct PreparedStt {
    pub(crate) provider: ProviderProfile,
    pub(crate) keys: KeyRing,
    pub(crate) model: String,
    pub(crate) cfg: MediaHttpConfig,
}

#[derive(Clone, Copy)]
pub(super) struct SttRunner<'a> {
    pub(super) storage: &'a Arc<StorageHandle>,
    pub(super) client: &'a crate::http_clients::HttpClient,
    pub(super) stt: Option<&'a PreparedStt>,
    pub(super) policy: FallbackPolicy,
    pub(super) stt_sem: &'a Semaphore,
}

pub(super) async fn load_fallback_policy_and_stt(
    storage: &Arc<StorageHandle>,
    fallback_audio_provider: Option<(&ProviderProfile, &str)>,
) -> Option<(FallbackPolicy, Option<PreparedStt>)> {
    let st_init = Arc::clone(storage);
    let fb_owned = fallback_audio_provider.map(|(p, k)| (p.clone(), k.to_owned()));
    crate::events::ok_or_warn(
        crate::off_worker::blocking(move || {
            let fb_ref = fb_owned.as_ref().map(|(p, k)| (p, k.as_str()));
            let policy = FallbackPolicy::load(&st_init, fb_ref.map(|(p, _)| p.id.as_str()));
            let stt = prepare_stt(&st_init, fb_ref);
            Ok((policy, stt))
        })
        .await,
        "media fallback preparation failed",
    )
}

fn prepare_stt(
    storage: &StorageHandle,
    provider_and_key: Option<(&ProviderProfile, &str)>,
) -> Option<PreparedStt> {
    let (provider, api_key) = provider_and_key?;
    let keys = KeyRing::from_vault_text(api_key);
    if keys.is_empty() && provider.requires_api_key() {
        return None;
    }
    let model = resolve_stt_model(storage, provider, None)?;
    let cfg = match MediaHttpConfig::load(storage, provider) {
        Ok(cfg) => cfg,
        Err(err) => {
            tracing::warn!(
                key = err.key.as_key(),
                provider_id = %provider.id,
                "media fallback stt http config load failed"
            );
            return None;
        }
    };
    Some(PreparedStt {
        provider: provider.clone(),
        keys,
        model,
        cfg,
    })
}

/// Trims `raw` and truncates it to a valid UTF-8 boundary of at most `max_bytes` bytes.
pub(super) fn trim_and_cap_utf8_bytes(raw: &str, max_bytes: usize) -> String {
    let trimmed = raw.trim();
    if trimmed.len() <= max_bytes {
        return trimmed.to_owned();
    }
    let mut end = max_bytes;
    while end > 0 && !trimmed.is_char_boundary(end) {
        end -= 1;
    }
    trimmed.get(..end).unwrap_or("").to_owned()
}

async fn call_stt_trimmed(
    client: &crate::http_clients::HttpClient,
    stt: &PreparedStt,
    att: &StoredAttachment,
    bytes: &[u8],
) -> BistreResult<(Option<u64>, UsageMetrics, String)> {
    let (provider, keys, model, cfg) = (&stt.provider, &stt.keys, &stt.model, &stt.cfg);
    let resp = match cfg.dialect {
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            transcribe_openai_audio(client, provider, keys, model, att, bytes, cfg).await?
        }
        ProviderDialect::GoogleGemini => {
            transcribe_gemini_audio(client, provider, keys, model, att, bytes, cfg).await?
        }
        ProviderDialect::Anthropic | ProviderDialect::Unknown => {
            return Err(crate::tool_spill::err_provider("stt_unsupported_dialect"));
        }
    };
    let trimmed = trim_and_cap_utf8_bytes(&resp.text, MAX_TRANSCRIPT_BYTES);
    if trimmed.is_empty() {
        return Err(crate::tool_spill::err_provider("stt_empty_text"));
    }
    Ok((resp.reported_seconds, resp.usage, trimmed))
}

async fn reserve_and_transcribe(
    storage: &Arc<StorageHandle>,
    client: &crate::http_clients::HttpClient,
    stt: &PreparedStt,
    catalog_rates: Option<ModelRates>,
    att: &StoredAttachment,
    bytes: &[u8],
) -> BistreResult<String> {
    let reservation = SttReservation::reserve_async(
        storage,
        &stt.provider,
        &stt.model,
        catalog_rates,
        &att.mime_type,
        bytes,
    )
    .await?;
    match call_stt_trimmed(client, stt, att, bytes).await {
        Ok((secs, usage, text)) => {
            reservation.settle_async(secs, &usage, &text).await;
            Ok(text)
        }
        Err(err) => {
            reservation.release_async().await;
            Err(err)
        }
    }
}

fn read_cached_transcript(path: &Path) -> Option<String> {
    match bistre_protocol::read_bounded_to_string(path, MAX_TRANSCRIPT_BYTES) {
        Ok(cached) if !cached.trim().is_empty() => Some(cached),
        Ok(_) => None,
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => None,
        Err(err) => {
            tracing::debug!(%err, "audio transcript cache read skipped");
            None
        }
    }
}

pub(super) async fn transcribe_audio_cached(
    data_dir: &Path,
    att: &StoredAttachment,
    runner: SttRunner<'_>,
) -> Option<String> {
    let cache_path = cache_dir_for(data_dir, &att.blake3_hex).join("transcript.txt");
    if !runner.policy.private_requests {
        let read_path = cache_path.clone();
        if let Some(cached) = crate::events::ok_or_debug(
            crate::off_worker::blocking(move || Ok(read_cached_transcript(&read_path))).await,
            "audio transcript cache lookup skipped",
        )
        .flatten()
        {
            return Some(cached);
        }
    }
    let stt = runner.stt?;
    let (dir, att_owned) = (data_dir.to_path_buf(), att.clone());
    let bytes = crate::events::ok_or_debug(
        crate::off_worker::blocking(move || Ok(read_attachment_bytes_capped(&dir, &att_owned)))
            .await,
        "audio attachment read skipped",
    )
    .flatten()?;
    let Ok(permit) = runner.stt_sem.acquire().await else {
        return None;
    };
    let res = reserve_and_transcribe(runner.storage, runner.client, stt, None, att, &bytes).await;
    drop(permit);
    let trimmed = crate::events::ok_or_warn(res, "audio fallback transcription skipped")?;
    if !runner.policy.private_requests {
        let payload = trimmed.as_bytes().to_vec();
        if let Err(err) = crate::off_worker::blocking(move || {
            bistre_protocol::atomic_write_bytes(&cache_path, &payload)
                .map_err(|e| crate::tool_spill::err_internal(format!("transcript_cache_write:{e}")))
        })
        .await
        {
            crate::events::debug_err(&err, "audio transcript cache write skipped");
        }
    }
    Some(trimmed)
}

/// Transcribes an already-prepared ephemeral WAV clip whose provider config and Wallet Shield
/// reservation were loaded in a single blocking hop.
pub(crate) async fn transcribe_prepared_ephemeral_wav(
    client: &crate::http_clients::HttpClient,
    stt: &PreparedStt,
    reservation: SttReservation,
    wav_bytes: &[u8],
) -> BistreResult<String> {
    let att = StoredAttachment {
        id: String::new(),
        name: "dictation.wav".to_owned(),
        mime_type: "audio/wav".to_owned(),
        blake3_hex: String::new(),
        blob_rel_path: String::new(),
        size_bytes: u64::try_from(wav_bytes.len()).unwrap_or(u64::MAX),
    };
    match call_stt_trimmed(client, stt, &att, wav_bytes).await {
        Ok((secs, usage, text)) => {
            reservation.settle_async(secs, &usage, &text).await;
            Ok(text)
        }
        Err(err) => {
            reservation.release_async().await;
            Err(err)
        }
    }
}

/// Transcribes an ephemeral WAV clip offline through [`crate::media::local_stt::LocalSttManager`]
/// with zero network I/O and zero Wallet Shield spend.
pub(crate) async fn transcribe_local_ephemeral_wav(
    local_stt: &crate::media::local_stt::LocalSttManager,
    model_id: Option<String>,
    wav_bytes: Vec<u8>,
) -> BistreResult<String> {
    let result = local_stt
        .transcribe(crate::media::local_stt::LocalTranscriptionRequest {
            audio: crate::media::local_stt::AudioSegment::Wav(wav_bytes),
            model_id,
            language: None,
        })
        .await
        .map_err(crate::media::local_stt::LocalSttError::into_bistre_error)?;
    let trimmed = trim_and_cap_utf8_bytes(&result.text, MAX_TRANSCRIPT_BYTES);
    if trimmed.is_empty() {
        return Err(crate::tool_spill::err_provider("stt_empty_text"));
    }
    Ok(trimmed)
}

/// Transcribes an ephemeral in-memory WAV clip (desktop dictation fallback) through an
/// audio-capable provider with audio-duration Wallet Shield billing and zero disk persistence.
#[cfg(test)]
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable dictation STT parameters keep billing and transport isolated."
)]
pub(crate) async fn transcribe_ephemeral_wav(
    storage: &Arc<StorageHandle>,
    client: &crate::http_clients::HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    catalog_rates: Option<ModelRates>,
    wav_bytes: &[u8],
) -> BistreResult<String> {
    let clean_model = model.trim();
    if clean_model.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
    }
    let len = u64::try_from(wav_bytes.len()).unwrap_or(u64::MAX);
    if wav_bytes.is_empty() || len > MAX_ATTACHMENT_BYTES {
        return Err(crate::tool_spill::err_invalid("dictation_invalid_wav"));
    }
    if keys.is_empty() && provider.requires_api_key() {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    let duration_ms = crate::media::pcm_audio::estimate_audio_duration_ms("audio/wav", wav_bytes);
    let (st_cfg, prov_cfg, model_owned) = (
        Arc::clone(storage),
        provider.clone(),
        clean_model.to_owned(),
    );
    let (cfg, reservation) = crate::off_worker::blocking(move || {
        let cfg = MediaHttpConfig::load(&st_cfg, &prov_cfg)?;
        let reservation = SttReservation::reserve_for_duration(
            &st_cfg,
            &prov_cfg,
            &model_owned,
            catalog_rates,
            duration_ms,
        )?;
        Ok((cfg, reservation))
    })
    .await?;
    let stt = PreparedStt {
        provider: provider.clone(),
        keys: keys.clone(),
        model: clean_model.to_owned(),
        cfg,
    };
    transcribe_prepared_ephemeral_wav(client, &stt, reservation, wav_bytes).await
}
