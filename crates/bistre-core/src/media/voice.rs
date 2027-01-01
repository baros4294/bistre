//! Native Live TTS playback synthesis, audio-character/duration pricing, and Live Voice targets.
//!
//! - Live TTS (`synthesize_speech_with_privacy`): supports Google Gemini TTS (`generateContent`
//!   with `responseModalities: ["AUDIO"]`, parsing `rate=<Hz>` into WAV) and `OpenAI` / Custom
//!   `/audio/speech`, routed through `KeyRing` rotation, `ProviderAdvancedPrefs`, custom headers,
//!   and explicit request/read timeouts.
//! - Live Voice (`LiveVoiceManager`): pure-Rust RFC 6455 TLS `WebSocket` client supporting
//!   Google Gemini Live (`BidiGenerateContent` via `x-goog-api-key` header or ephemeral token via
//!   `BidiGenerateContentConstrained`) and `OpenAI` Realtime GA (`/v1/realtime`).

use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderDialect, ProviderProfile,
    UsageMetrics,
};

pub(crate) use super::live_voice_wire::live_ws_target_with_auth;
pub use super::live_voice_wire::{LiveTarget, live_ws_target};
use super::media_gen_http::MediaHttpConfig;
pub(crate) use super::pcm_audio::wrap_pcm16_as_wav;
use super::pcm_audio::{
    AUDIO_TOKENS_PER_SECOND, audio_duration_to_tokens, estimate_audio_duration_ms,
};
#[cfg(test)]
use super::voice_tts::build_openai_tts_body;
use super::voice_tts::{synthesize_gemini_tts, synthesize_openai_tts};
pub(crate) use crate::live_voice::LiveVoiceManager;
use crate::{
    credentials::{KeyRing, resolve_base_url},
    custom_headers::CustomHeader,
    providers::AuthMode,
    registry::ModelRates,
};

const MAX_TTS_TEXT_CHARS: usize = 8_000;
pub(super) const MAX_TTS_AUDIO_BYTES: usize = 24 * 1024 * 1024;
pub(crate) const MAX_WS_FRAME_BYTES: usize = 8 * 1024 * 1024;
pub(crate) const LIVE_VOICE_CHANNEL_CAP: usize = 64;
/// Conservative speaking rate (characters/second) for pre-flight audio-token TTS reservations.
const TTS_CHARS_PER_SECOND: u64 = 12;

/// Returns `voice` when non-empty, else the dialect's default voice.
pub(crate) fn voice_or_default(dialect: ProviderDialect, voice: &str) -> &str {
    match voice.trim() {
        "" => match dialect {
            ProviderDialect::GoogleGemini => "Kore",
            _ => "alloy",
        },
        named => named,
    }
}

fn compute_tts_cost(
    dialect: ProviderDialect,
    rates: &ModelRates,
    text: &str,
    audio_bytes: Option<&[u8]>,
) -> Option<(MoneyMicros, u64, u64)> {
    let chars =
        u64::try_from(text.trim().chars().take(MAX_TTS_TEXT_CHARS).count()).unwrap_or(u64::MAX);
    if chars == 0 {
        return Some((MoneyMicros::ZERO, 0, 0));
    }
    if rates.per_mchar_micros.is_some_and(|r| r > 0) {
        return rates.speech_cost(chars).map(|cost| (cost, chars, 0));
    }
    if rates.audio_output_per_mtok.is_some_and(|r| r > 0) || rates.output_per_mtok > 0 {
        let audio_tokens = match audio_bytes {
            Some(bytes) => audio_duration_to_tokens(estimate_audio_duration_ms("audio/wav", bytes)),
            None => chars
                .div_ceil(TTS_CHARS_PER_SECOND)
                .max(1)
                .saturating_mul(AUDIO_TOKENS_PER_SECOND),
        };
        let input_tokens = chars.div_ceil(4).max(1);
        let usage = UsageMetrics {
            input_tokens,
            output_tokens: audio_tokens,
            output_audio_tokens: audio_tokens,
            ..UsageMetrics::default()
        };
        return rates
            .cost_for_dialect(dialect, &usage)
            .map(|cost| (cost, input_tokens, audio_tokens));
    }
    rates.speech_cost(chars).map(|cost| (cost, chars, 0))
}

/// Estimates TTS synthesis cost in micro-USD using audio-character rates (`per_mchar_micros`)
/// or audio-output duration rates (`audio_output_per_mtok`), never plain text-input tokens alone.
pub(crate) fn estimate_tts_cost_micros(
    dialect: ProviderDialect,
    rates: &ModelRates,
    text: &str,
) -> Option<MoneyMicros> {
    compute_tts_cost(dialect, rates, text, None).map(|(cost, _, _)| cost)
}

/// Computes settled TTS cost `(cost, input_units, output_audio_tokens)` after synthesis using
/// `per_mchar_micros` when character-billed or parsed audio duration when audio-token-billed.
pub(crate) fn settle_tts_cost_micros(
    dialect: ProviderDialect,
    rates: &ModelRates,
    text: &str,
    audio_bytes: &[u8],
) -> Option<(MoneyMicros, u64, u64)> {
    compute_tts_cost(dialect, rates, text, Some(audio_bytes))
}

/// Explicit options for TTS synthesis including privacy, auth mode, headers, and HTTPS policy.
#[derive(Debug, Clone)]
pub(crate) struct SpeechOptions<'a> {
    pub voice: Option<&'a str>,
    pub audio: Option<&'a crate::media_pick::AudioPick>,
    pub require_pcm_wav: bool,
    pub private_requests: bool,
    pub allow_insecure_http: bool,
    pub auth_mode: AuthMode,
    pub extra_headers: Vec<CustomHeader>,
}

impl Default for SpeechOptions<'_> {
    fn default() -> Self {
        Self {
            voice: None,
            audio: None,
            require_pcm_wav: false,
            private_requests: true,
            allow_insecure_http: false,
            auth_mode: AuthMode::Native,
            extra_headers: Vec::new(),
        }
    }
}

impl<'a> SpeechOptions<'a> {
    /// Builds speech options hydrated from persisted privacy, provider-advanced, and overrides.
    pub(crate) fn for_engine(
        storage: &bistre_storage::StorageHandle,
        provider_id: &str,
        voice: Option<&'a str>,
    ) -> BistreResult<Self> {
        let adv = crate::provider_prefs::load_provider_advanced(storage, provider_id);
        let overrides = crate::provider_prefs::load_provider_overrides(storage, provider_id)?;
        Ok(Self {
            voice,
            audio: None,
            require_pcm_wav: false,
            private_requests: crate::privacy_policy::load_private_requests_fail_closed(storage),
            allow_insecure_http: adv.allow_insecure_http,
            auth_mode: adv.auth_mode,
            extra_headers: overrides.headers,
        })
    }
}

pub(crate) async fn synthesize_speech_with_privacy(
    http: &bistre_platform::http_clients::HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    text: &str,
    opts: &SpeechOptions<'_>,
) -> BistreResult<Vec<u8>> {
    let clean_text: String = text.trim().chars().take(MAX_TTS_TEXT_CHARS).collect();
    if clean_text.is_empty() {
        return Err(crate::tool_spill::err_invalid("tts_empty_text"));
    }
    let clean_model = model.trim();
    if clean_model.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
    }
    let base = resolve_base_url(provider.dialect, &provider.base_url);
    crate::privacy_policy::require_secure_provider_url(&base, opts.allow_insecure_http)?;
    let cfg = MediaHttpConfig {
        dialect: provider.dialect,
        auth_mode: opts.auth_mode,
        allow_insecure_http: opts.allow_insecure_http,
        extra_headers: opts.extra_headers.clone(),
    };
    let chosen_voice = opts
        .audio
        .and_then(|o| o.voice.as_deref())
        .or(opts.voice)
        .unwrap_or("");
    let voice_name = voice_or_default(provider.dialect, chosen_voice);

    match provider.dialect {
        ProviderDialect::GoogleGemini => {
            let prompt_text = match opts.audio.and_then(|o| o.instructions.as_deref()) {
                Some(instr) => format!("{instr}\n\n{clean_text}")
                    .chars()
                    .take(MAX_TTS_TEXT_CHARS)
                    .collect(),
                None => clean_text,
            };
            synthesize_gemini_tts(
                http,
                provider,
                keys,
                &cfg,
                &base,
                clean_model,
                &prompt_text,
                voice_name,
            )
            .await
        }
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            synthesize_openai_tts(
                http,
                provider,
                keys,
                &cfg,
                &base,
                clean_model,
                &clean_text,
                voice_name,
                opts,
            )
            .await
        }
        ProviderDialect::Anthropic | ProviderDialect::Unknown => {
            Err(crate::tool_spill::err_provider("tts_unsupported_dialect"))
        }
    }
}

#[cfg(test)]
#[path = "voice_tests.rs"]
mod tests;
