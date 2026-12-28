//! Native Live TTS playback synthesis, audio-character/duration pricing, and Live Voice targets.
//!
//! - **Live TTS** (`synthesize_speech_with_privacy`): supports Google Gemini TTS (`generateContent`
//!   with `responseModalities: ["AUDIO"]`, parsing `rate=<Hz>` into WAV) and `OpenAI` / Custom
//!   `/audio/speech`, routed through `KeyRing` rotation, `ProviderAdvancedPrefs`, custom headers,
//!   and explicit request/read timeouts.
//! - **Live Voice** (`LiveVoiceManager`): pure-Rust RFC 6455 TLS `WebSocket` client supporting
//!   Google Gemini Live (`BidiGenerateContent` via `x-goog-api-key` header or ephemeral token via
//!   `BidiGenerateContentConstrained`) and `OpenAI` Realtime GA (`/v1/realtime`).

use std::borrow::Cow;
use std::time::Duration;

use crate::http_types::{CONTENT_TYPE, HeaderMap, HeaderValue};
use base64::Engine as _;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderDialect, ProviderProfile,
    UsageMetrics,
};
use serde::Serialize;

pub(crate) use super::live_voice_wire::live_ws_target_with_auth;
pub use super::live_voice_wire::{LiveTarget, live_ws_target};
use super::media_gen_http::{MediaHttpConfig, build_media_request, key_attempt_slots};
pub(crate) use super::pcm_audio::wrap_pcm16_as_wav;
use super::pcm_audio::{
    AUDIO_TOKENS_PER_SECOND, audio_duration_to_tokens, estimate_audio_duration_ms,
    parse_pcm_sample_rate_hz,
};
pub(crate) use crate::live_voice::LiveVoiceManager;
use crate::{
    credentials::{KeyRing, is_key_failover_status, resolve_base_url},
    custom_headers::CustomHeader,
};
use crate::{providers::AuthMode, registry::ModelRates};

const MAX_TTS_TEXT_CHARS: usize = 8_000;
const MAX_TTS_AUDIO_BYTES: usize = 24 * 1024 * 1024;
pub(crate) const MAX_WS_FRAME_BYTES: usize = 8 * 1024 * 1024;
pub(crate) const LIVE_VOICE_CHANNEL_CAP: usize = 64;
/// Per-attempt HTTP request timeout for TTS synthesis.
const TTS_REQUEST_TIMEOUT: Duration = Duration::from_mins(1);
/// Body-read timeout for a TTS audio stream.
const TTS_BODY_READ_TIMEOUT: Duration = Duration::from_mins(1);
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

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable HTTP parameters keep TTS key-rotation POST pure and testable."
)]
async fn post_tts_with_rotation(
    http: &crate::http_clients::HttpClient,
    url: &str,
    base_url: &str,
    keys: &KeyRing,
    cfg: &MediaHttpConfig,
    payload: Vec<u8>,
    max_bytes: usize,
) -> BistreResult<Vec<u8>> {
    let slots = key_attempt_slots(keys, base_url)?;
    for (idx, key) in slots.iter().enumerate() {
        let mut headers = HeaderMap::new();
        headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
        let target = build_media_request(url, cfg, *key, &mut headers)?;
        let resp = http
            .post(target)
            .headers(headers)
            .body(payload.clone())
            .timeout(TTS_REQUEST_TIMEOUT)
            .send()
            .await
            .map_err(|_| crate::tool_spill::err_provider("tts_connect"))?;
        let status = resp.status().as_u16();
        if is_key_failover_status(status) && idx + 1 < slots.len() {
            continue;
        }
        if !resp.status().is_success() {
            return Err(crate::tool_spill::err_provider(format!(
                "tts_http_{status}"
            )));
        }
        return tokio::time::timeout(
            TTS_BODY_READ_TIMEOUT,
            crate::http_clients::read_body_capped(
                resp,
                max_bytes,
                crate::tool_spill::err_stream("tts_read"),
                crate::tool_spill::err_invalid("tts_audio_too_large"),
            ),
        )
        .await
        .map_err(|_| crate::tool_spill::err_stream("tts_read_timeout"))?;
    }
    Err(BistreError::new(DiagnosticKey::ProviderNotConfigured))
}

pub(crate) async fn synthesize_speech_with_privacy(
    http: &crate::http_clients::HttpClient,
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

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiTtsBody<'a> {
    contents: [GeminiTtsContent<'a>; 1],
    generation_config: GeminiTtsGenerationConfig<'a>,
}

#[derive(Serialize)]
struct GeminiTtsContent<'a> {
    role: &'static str,
    parts: [GeminiTtsTextPart<'a>; 1],
}

#[derive(Serialize)]
struct GeminiTtsTextPart<'a> {
    text: &'a str,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiTtsGenerationConfig<'a> {
    response_modalities: [&'static str; 1],
    speech_config: GeminiTtsSpeechConfig<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiTtsSpeechConfig<'a> {
    voice_config: GeminiTtsVoiceConfig<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiTtsVoiceConfig<'a> {
    prebuilt_voice_config: GeminiTtsPrebuiltVoiceConfig<'a>,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiTtsPrebuiltVoiceConfig<'a> {
    voice_name: &'a str,
}

#[derive(bistre_protocol::MapDeserialize)]
struct GeminiTtsResponse<'a> {
    #[serde(borrow)]
    candidates: Option<Vec<GeminiTtsCandidate<'a>>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct GeminiTtsCandidate<'a> {
    #[serde(borrow)]
    content: Option<GeminiTtsResponseContent<'a>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct GeminiTtsResponseContent<'a> {
    #[serde(borrow)]
    parts: Option<Vec<GeminiTtsResponsePart<'a>>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct GeminiTtsResponsePart<'a> {
    #[serde(rename = "inlineData", alias = "inline_data", borrow)]
    inline_data: Option<GeminiTtsInlineData<'a>>,
}

#[derive(bistre_protocol::MapDeserialize)]
struct GeminiTtsInlineData<'a> {
    #[serde(borrow)]
    data: Option<Cow<'a, str>>,
    #[serde(rename = "mimeType", alias = "mime_type", borrow)]
    mime_type: Option<Cow<'a, str>>,
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep Gemini TTS serialization pure and testable."
)]
async fn synthesize_gemini_tts(
    http: &crate::http_clients::HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    cfg: &MediaHttpConfig,
    base: &str,
    clean_model: &str,
    clean_text: &str,
    voice_name: &str,
) -> BistreResult<Vec<u8>> {
    let model_slug = clean_model.strip_prefix("models/").unwrap_or(clean_model);
    let root = ProviderDialect::GoogleGemini.api_root(base);
    let url = format!("{root}/v1beta/models/{model_slug}:generateContent");
    let body = GeminiTtsBody {
        contents: [GeminiTtsContent {
            role: "user",
            parts: [GeminiTtsTextPart { text: clean_text }],
        }],
        generation_config: GeminiTtsGenerationConfig {
            response_modalities: ["AUDIO"],
            speech_config: GeminiTtsSpeechConfig {
                voice_config: GeminiTtsVoiceConfig {
                    prebuilt_voice_config: GeminiTtsPrebuiltVoiceConfig { voice_name },
                },
            },
        },
    };
    let payload =
        serde_json::to_vec(&body).map_err(|_| crate::tool_spill::err_invalid("tts_json_encode"))?;
    let raw_json = post_tts_with_rotation(
        http,
        &url,
        &provider.base_url,
        keys,
        cfg,
        payload,
        MAX_TTS_AUDIO_BYTES.saturating_mul(2),
    )
    .await?;
    let raw_text =
        std::str::from_utf8(&raw_json).map_err(|_| crate::tool_spill::err_stream("tts_json"))?;
    let payload: GeminiTtsResponse<'_> =
        serde_json::from_str(raw_text).map_err(|_| crate::tool_spill::err_stream("tts_json"))?;
    let inline = payload
        .candidates
        .as_deref()
        .and_then(|c| c.first())
        .and_then(|c| c.content.as_ref())
        .and_then(|c| c.parts.as_deref())
        .and_then(|p| p.first())
        .and_then(|p| p.inline_data.as_ref())
        .ok_or_else(|| crate::tool_spill::err_provider("tts_no_audio"))?;
    let b64 = inline
        .data
        .as_deref()
        .ok_or_else(|| crate::tool_spill::err_provider("tts_no_data"))?;
    let mime = inline
        .mime_type
        .as_deref()
        .unwrap_or("audio/L16;rate=24000");
    let raw = base64::engine::general_purpose::STANDARD
        .decode(b64)
        .map_err(|_| crate::tool_spill::err_provider("tts_b64"))?;
    if raw.is_empty() {
        return Err(crate::tool_spill::err_provider("tts_empty_audio"));
    }
    if raw.len() > MAX_TTS_AUDIO_BYTES {
        return Err(crate::tool_spill::err_invalid("tts_audio_too_large"));
    }
    if mime.to_ascii_lowercase().contains("wav") || raw.starts_with(b"RIFF") {
        Ok(raw)
    } else {
        Ok(wrap_pcm16_as_wav(&raw, parse_pcm_sample_rate_hz(mime)))
    }
}

#[derive(Serialize)]
struct OpenAiTtsBody<'a> {
    model: &'a str,
    input: &'a str,
    voice: &'a str,
    response_format: &'a str,
    #[serde(skip_serializing_if = "Option::is_none")]
    speed: Option<crate::request_body::MilliNumber>,
    #[serde(skip_serializing_if = "Option::is_none")]
    instructions: Option<&'a str>,
    #[serde(skip_serializing_if = "Option::is_none")]
    duration: Option<u32>,
    #[serde(skip_serializing_if = "Option::is_none")]
    provider: Option<crate::request_body::OpenRouterProviderPref>,
}

fn build_openai_tts_body<'a>(
    base: &str,
    model: &'a str,
    input: &'a str,
    voice: &'a str,
    response_format: &'a str,
    speech_opts: &'a SpeechOptions<'a>,
) -> OpenAiTtsBody<'a> {
    let openrouter = crate::privacy_policy::is_canonical_openrouter_url(base);
    let opts = speech_opts.audio;
    OpenAiTtsBody {
        model,
        input,
        voice,
        response_format,
        speed: opts
            .and_then(|o| o.speed_milli)
            .map(crate::request_body::MilliNumber),
        instructions: opts.and_then(|o| o.instructions.as_deref()),
        duration: opts.and_then(|o| o.duration_s),
        provider: openrouter.then(|| crate::request_body::OpenRouterProviderPref {
            data_collection: "deny",
            zdr: speech_opts.private_requests.then_some(true),
        }),
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep OpenAI TTS serialization pure and testable."
)]
async fn synthesize_openai_tts(
    http: &crate::http_clients::HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    cfg: &MediaHttpConfig,
    base: &str,
    clean_model: &str,
    clean_text: &str,
    voice_name: &str,
    speech_opts: &SpeechOptions<'_>,
) -> BistreResult<Vec<u8>> {
    let options = speech_opts.audio;
    let url = format!("{base}/audio/speech");
    let openrouter = crate::privacy_policy::is_canonical_openrouter_url(base);
    let wire_fmt = if openrouter {
        "pcm"
    } else if speech_opts.require_pcm_wav {
        "wav"
    } else {
        options
            .and_then(|o| o.output_format.as_deref())
            .unwrap_or("wav")
    };
    let body = build_openai_tts_body(
        base,
        clean_model,
        clean_text,
        voice_name,
        wire_fmt,
        speech_opts,
    );
    let payload =
        serde_json::to_vec(&body).map_err(|_| crate::tool_spill::err_invalid("tts_json_encode"))?;
    let bytes = post_tts_with_rotation(
        http,
        &url,
        &provider.base_url,
        keys,
        cfg,
        payload,
        MAX_TTS_AUDIO_BYTES,
    )
    .await?;
    validate_tts_payload(&bytes, wire_fmt, speech_opts.require_pcm_wav)?;
    if wire_fmt == "pcm" {
        return Ok(wrap_pcm16_as_wav(
            &bytes,
            crate::media_wire::CHAT_AUDIO_RATE_HZ,
        ));
    }
    Ok(bytes)
}

fn validate_tts_payload(bytes: &[u8], wire_fmt: &str, require_pcm_wav: bool) -> BistreResult<()> {
    if bytes.is_empty() {
        return Err(crate::tool_spill::err_provider("tts_empty_audio"));
    }
    let trimmed = bytes.iter().copied().find(|b| !b.is_ascii_whitespace());
    if matches!(trimmed, Some(b'{' | b'[' | b'<')) && std::str::from_utf8(bytes).is_ok() {
        return Err(crate::tool_spill::err_provider("tts_non_audio_payload"));
    }
    if require_pcm_wav && wire_fmt == "wav" {
        let valid_wav = bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WAVE".as_slice());
        if !valid_wav {
            return Err(crate::tool_spill::err_provider("tts_invalid_wav"));
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "voice_tests.rs"]
mod tests;
