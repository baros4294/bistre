//! Native Live TTS playback synthesis, audio-character/duration pricing, and Live Voice targets.
//!
//! - **Live TTS** (`synthesize_speech_with_privacy`): supports Google Gemini TTS (`generateContent`
//!   with `responseModalities: ["AUDIO"]`, parsing `rate=<Hz>` into WAV) and `OpenAI` / Custom
//!   `/audio/speech`, routed through `KeyRing` rotation, `ProviderAdvancedPrefs`, custom headers,
//!   and explicit request/read timeouts.
//! - **Live Voice** (`LiveVoiceManager`): pure-Rust RFC 6455 TLS `WebSocket` client supporting
//!   Google Gemini Live (`BidiGenerateContent` via `x-goog-api-key` header or ephemeral token via
//!   `BidiGenerateContentConstrained`) and `OpenAI` Realtime GA (`/v1/realtime`).

use std::time::Duration;

use base64::Engine as _;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, MoneyMicros, ProviderDialect, ProviderProfile,
    UsageMetrics,
};
use reqwest::header::{CONTENT_TYPE, HeaderMap, HeaderValue};
use serde_json::{Value, json};

pub(crate) use super::live_voice_wire::live_ws_target_with_auth;
pub use super::live_voice_wire::{LiveTarget, live_ws_target};
use super::media_gen_http::{MediaHttpConfig, build_media_url_and_headers, key_attempt_slots};
pub(crate) use super::pcm_audio::wrap_pcm16_as_wav;
use super::pcm_audio::{
    AUDIO_TOKENS_PER_SECOND, audio_duration_to_tokens, estimate_audio_duration_ms,
    parse_pcm_sample_rate_hz,
};
use crate::credentials::{KeyRing, is_key_failover_status, resolve_base_url};
use crate::custom_headers::CustomHeader;
pub(crate) use crate::live_voice::LiveVoiceManager;
use crate::providers::AuthMode;
use crate::registry::ModelRates;

const MAX_TTS_TEXT_CHARS: usize = 8_000;
const MAX_TTS_AUDIO_BYTES: usize = 24 * 1024 * 1024;
pub(crate) const MAX_WS_FRAME_BYTES: usize = 8 * 1024 * 1024;
pub(crate) const LIVE_VOICE_CHANNEL_CAP: usize = 64;
/// Per-attempt HTTP request timeout for TTS synthesis (`A-091`).
const TTS_REQUEST_TIMEOUT: Duration = Duration::from_secs(60);
/// Body-read timeout for a TTS audio stream (`A-091`).
const TTS_BODY_READ_TIMEOUT: Duration = Duration::from_secs(60);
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

/// Estimates TTS synthesis cost in micro-USD using audio-character rates (`per_mchar_micros`)
/// or audio-output duration rates (`audio_output_per_mtok`), never plain text-input tokens alone.
pub(crate) fn estimate_tts_cost_micros(
    dialect: ProviderDialect,
    rates: &ModelRates,
    text: &str,
) -> Option<MoneyMicros> {
    let chars =
        u64::try_from(text.trim().chars().take(MAX_TTS_TEXT_CHARS).count()).unwrap_or(u64::MAX);
    if chars == 0 {
        return Some(MoneyMicros::ZERO);
    }
    if rates.per_mchar_micros.is_some_and(|r| r > 0) {
        return rates.speech_cost(chars);
    }
    if rates.audio_output_per_mtok.is_some_and(|r| r > 0) || rates.output_per_mtok > 0 {
        let est_secs = chars.div_ceil(TTS_CHARS_PER_SECOND).max(1);
        let audio_tokens = est_secs.saturating_mul(AUDIO_TOKENS_PER_SECOND);
        let input_tokens = chars.div_ceil(4).max(1);
        let usage = UsageMetrics {
            input_tokens,
            output_tokens: audio_tokens,
            output_audio_tokens: audio_tokens,
            ..UsageMetrics::default()
        };
        return rates.cost_for_dialect(dialect, &usage);
    }
    rates.speech_cost(chars)
}

/// Computes settled TTS cost `(cost, input_units, output_audio_tokens)` after synthesis using
/// `per_mchar_micros` when character-billed or parsed audio duration when audio-token-billed.
pub(crate) fn settle_tts_cost_micros(
    dialect: ProviderDialect,
    rates: &ModelRates,
    text: &str,
    audio_bytes: &[u8],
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
        let dur_ms = estimate_audio_duration_ms("audio/wav", audio_bytes);
        let audio_tokens = audio_duration_to_tokens(dur_ms);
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
    http: &reqwest::Client,
    url: &str,
    base_url: &str,
    keys: &KeyRing,
    cfg: &MediaHttpConfig,
    body: &Value,
    max_bytes: usize,
) -> BistreResult<Vec<u8>> {
    let slots = key_attempt_slots(keys, base_url)?;
    for (idx, key) in slots.iter().enumerate() {
        let mut headers = HeaderMap::new();
        headers.insert(CONTENT_TYPE, HeaderValue::from_static("application/json"));
        let target = build_media_url_and_headers(url, cfg, *key, &mut headers)?;
        let resp = http
            .post(target)
            .headers(headers)
            .json(body)
            .timeout(TTS_REQUEST_TIMEOUT)
            .send()
            .await
            .map_err(|_| {
                BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "tts_connect")
            })?;
        let status = resp.status().as_u16();
        if is_key_failover_status(status) && idx + 1 < slots.len() {
            continue;
        }
        if !resp.status().is_success() {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                format!("tts_http_{status}"),
            ));
        }
        return tokio::time::timeout(
            TTS_BODY_READ_TIMEOUT,
            crate::http_clients::read_body_capped(
                resp,
                max_bytes,
                BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "tts_read"),
                BistreError::with_detail(DiagnosticKey::InvalidInput, "tts_audio_too_large"),
            ),
        )
        .await
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "tts_read_timeout")
        })?;
    }
    Err(BistreError::new(DiagnosticKey::ProviderNotConfigured))
}

pub(crate) async fn synthesize_speech_with_privacy(
    http: &reqwest::Client,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    text: &str,
    opts: &SpeechOptions<'_>,
) -> BistreResult<Vec<u8>> {
    let clean_text: String = text.trim().chars().take(MAX_TTS_TEXT_CHARS).collect();
    if clean_text.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "tts_empty_text",
        ));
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
        ProviderDialect::Anthropic => Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "tts_unsupported_dialect",
        )),
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep Gemini TTS serialization pure and testable."
)]
async fn synthesize_gemini_tts(
    http: &reqwest::Client,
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
    let body = json!({
        "contents": [{ "role": "user", "parts": [{ "text": clean_text }] }],
        "generationConfig": {
            "responseModalities": ["AUDIO"],
            "speechConfig": {
                "voiceConfig": {
                    "prebuiltVoiceConfig": { "voiceName": voice_name }
                }
            }
        }
    });
    let raw_json = post_tts_with_rotation(
        http,
        &url,
        &provider.base_url,
        keys,
        cfg,
        &body,
        MAX_TTS_AUDIO_BYTES.saturating_mul(2),
    )
    .await?;
    let payload: Value = serde_json::from_slice(&raw_json).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "tts_json")
    })?;
    let inline = payload
        .pointer("/candidates/0/content/parts/0/inlineData")
        .or_else(|| payload.pointer("/candidates/0/content/parts/0/inline_data"))
        .ok_or_else(|| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "tts_no_audio")
        })?;
    let b64 = inline.get("data").and_then(Value::as_str).ok_or_else(|| {
        BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "tts_no_data")
    })?;
    let mime = inline
        .get("mimeType")
        .or_else(|| inline.get("mime_type"))
        .and_then(Value::as_str)
        .unwrap_or("audio/L16;rate=24000");
    let raw = base64::engine::general_purpose::STANDARD
        .decode(b64)
        .map_err(|_| BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "tts_b64"))?;
    if raw.is_empty() {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "tts_empty_audio",
        ));
    }
    if raw.len() > MAX_TTS_AUDIO_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "tts_audio_too_large",
        ));
    }
    if mime.to_ascii_lowercase().contains("wav") || raw.starts_with(b"RIFF") {
        Ok(raw)
    } else {
        Ok(wrap_pcm16_as_wav(&raw, parse_pcm_sample_rate_hz(mime)))
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep OpenAI TTS serialization pure and testable."
)]
async fn synthesize_openai_tts(
    http: &reqwest::Client,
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
    let openrouter = bistre_protocol::dialect::is_openrouter_base(base);
    let wire_fmt = if openrouter {
        "pcm"
    } else if speech_opts.require_pcm_wav {
        "wav"
    } else {
        options
            .and_then(|o| o.output_format.as_deref())
            .unwrap_or("wav")
    };
    let mut obj = serde_json::Map::new();
    obj.insert("model".to_owned(), Value::String(clean_model.to_owned()));
    obj.insert("input".to_owned(), Value::String(clean_text.to_owned()));
    obj.insert("voice".to_owned(), Value::String(voice_name.to_owned()));
    obj.insert(
        "response_format".to_owned(),
        Value::String(wire_fmt.to_owned()),
    );
    if let Some(opts) = options {
        if let Some(speed) = opts.speed_milli {
            obj.insert(
                "speed".to_owned(),
                crate::request_body::milli_to_json_number(speed),
            );
        }
        if let Some(instr) = opts.instructions.as_deref() {
            obj.insert("instructions".to_owned(), Value::String(instr.to_owned()));
        }
        if let Some(duration_s) = opts.duration_s {
            obj.insert("duration".to_owned(), Value::from(duration_s));
        }
    }
    let mut body = Value::Object(obj);
    if openrouter {
        crate::privacy_policy::apply_openrouter_media_privacy(
            &mut body,
            base,
            speech_opts.private_requests,
        );
    }
    let bytes = post_tts_with_rotation(
        http,
        &url,
        &provider.base_url,
        keys,
        cfg,
        &body,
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
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "tts_empty_audio",
        ));
    }
    let trimmed = bytes.iter().copied().find(|b| !b.is_ascii_whitespace());
    if matches!(trimmed, Some(b'{' | b'[' | b'<')) && std::str::from_utf8(bytes).is_ok() {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "tts_non_audio_payload",
        ));
    }
    if require_pcm_wav && wire_fmt == "wav" {
        let valid_wav = bytes.starts_with(b"RIFF") && bytes.get(8..12) == Some(b"WAVE".as_slice());
        if !valid_wav {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "tts_invalid_wav",
            ));
        }
    }
    Ok(())
}

#[cfg(test)]
#[path = "voice_tests.rs"]
mod tests;
