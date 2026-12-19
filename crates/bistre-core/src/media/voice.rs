//! Native Live TTS playback synthesis and Live Voice bidirectional audio WebSocket sessions.
//!
//! - **Live TTS** (`synthesize_speech`): supports Google Gemini TTS (`generateContent` with
//!   `responseModalities: ["AUDIO"]`, wrapping raw 24 kHz 16-bit mono PCM into a standard WAV)
//!   and `OpenAI` / Custom `/audio/speech` endpoints.
//! - **Live Voice** (`LiveVoiceManager`): pure-Rust RFC 6455 TLS WebSocket client over
//!   `tokio-rustls` + `rustls-platform-verifier` (zero `unsafe`, zero extra crates) supporting
//!   both Google Gemini Live API (`BidiGenerateContent`) and `OpenAI` Realtime/Live (`/v1/realtime`).

use base64::Engine as _;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ProviderDialect, ProviderProfile};
use serde_json::{Value, json};

use crate::credentials::{KeyRing, apply_auth_header, resolve_base_url};
pub(crate) use crate::live_voice::LiveVoiceManager;

const MAX_TTS_TEXT_CHARS: usize = 8_000;
const MAX_TTS_AUDIO_BYTES: usize = 24 * 1024 * 1024;
pub(crate) const MAX_WS_FRAME_BYTES: usize = 8 * 1024 * 1024;
pub(crate) const LIVE_VOICE_CHANNEL_CAP: usize = 64;

/// Wraps raw 16-bit signed little-endian mono PCM into a valid 44-byte RIFF/WAVE container.
pub(crate) fn wrap_pcm16_as_wav(pcm: &[u8], sample_rate_hz: u32) -> Vec<u8> {
    let data_len = u32::try_from(pcm.len()).unwrap_or(u32::MAX - 36);
    let byte_rate = sample_rate_hz.saturating_mul(2);
    let mut wav = Vec::with_capacity(44 + pcm.len());
    wav.extend_from_slice(b"RIFF");
    wav.extend_from_slice(&data_len.saturating_add(36).to_le_bytes());
    wav.extend_from_slice(b"WAVE");
    wav.extend_from_slice(b"fmt ");
    wav.extend_from_slice(&16_u32.to_le_bytes()); // PCM chunk size
    wav.extend_from_slice(&1_u16.to_le_bytes()); // PCM format
    wav.extend_from_slice(&1_u16.to_le_bytes()); // mono
    wav.extend_from_slice(&sample_rate_hz.to_le_bytes());
    wav.extend_from_slice(&byte_rate.to_le_bytes());
    wav.extend_from_slice(&2_u16.to_le_bytes()); // block align
    wav.extend_from_slice(&16_u16.to_le_bytes()); // bits per sample
    wav.extend_from_slice(b"data");
    wav.extend_from_slice(&data_len.to_le_bytes());
    wav.extend_from_slice(pcm);
    wav
}

/// Synthesizes spoken audio (WAV bytes) for `text` using the provider's native TTS endpoint.
/// `voice` when one is named, else the provider's own default voice.
pub(crate) fn voice_or_default(dialect: ProviderDialect, voice: &str) -> &str {
    match voice.trim() {
        "" => match dialect {
            ProviderDialect::GoogleGemini => "Kore",
            _ => "alloy",
        },
        named => named,
    }
}

/// Explicit options for TTS synthesis including privacy and HTTPS policy (`D4-04`, `A-029`).
#[derive(Debug, Clone, Copy)]
pub(crate) struct SpeechOptions<'a> {
    pub voice: Option<&'a str>,
    pub audio: Option<&'a crate::media_pick::AudioPick>,
    pub private_requests: bool,
    pub allow_insecure_http: bool,
}

impl Default for SpeechOptions<'_> {
    fn default() -> Self {
        Self {
            voice: None,
            audio: None,
            private_requests: true,
            allow_insecure_http: false,
        }
    }
}

impl<'a> SpeechOptions<'a> {
    /// Builds speech options hydrated from persisted privacy & provider-advanced settings.
    pub(crate) fn for_engine(
        storage: &bistre_storage::StorageHandle,
        provider_id: &str,
        voice: Option<&'a str>,
    ) -> Self {
        let adv = crate::provider_prefs::load_provider_advanced(storage, provider_id);
        Self {
            voice,
            audio: None,
            private_requests: crate::privacy_policy::load_private_requests_fail_closed(storage),
            allow_insecure_http: adv.allow_insecure_http,
        }
    }
}

/// Where and how a live-voice WebSocket connects (redacts query credentials and auth headers).
#[derive(PartialEq, Eq)]
pub struct LiveTarget {
    pub(crate) host: String,
    pub(crate) port: u16,
    pub(crate) is_tls: bool,
    pub(crate) path_and_query: String,
    pub(crate) headers: Vec<(String, String)>,
}

impl std::fmt::Debug for LiveTarget {
    fn fmt(&self, f: &mut std::fmt::Formatter<'_>) -> std::fmt::Result {
        let path_redacted = match self.path_and_query.split_once('?') {
            Some((path, _)) => format!("{path}?[REDACTED]"),
            None => self.path_and_query.clone(),
        };
        let redacted_headers: Vec<(&str, &str)> = self
            .headers
            .iter()
            .map(|(k, _)| (k.as_str(), "[REDACTED]"))
            .collect();
        f.debug_struct("LiveTarget")
            .field("host", &self.host)
            .field("port", &self.port)
            .field("is_tls", &self.is_tls)
            .field("path", &path_redacted)
            .field("headers", &redacted_headers)
            .finish()
    }
}

/// Builds the live-voice WebSocket target (refusing plaintext `ws://` for non-loopback hosts).
pub fn live_ws_target(
    dialect: ProviderDialect,
    base_url: &str,
    model: &str,
    api_key: &str,
) -> BistreResult<LiveTarget> {
    let is_local = crate::net::is_loopback_url(base_url);
    if api_key.is_empty() && !is_local {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    let base = resolve_base_url(dialect, base_url);
    let parsed = reqwest::Url::parse(&base).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "live_invalid_base_url")
    })?;
    let host = parsed
        .host_str()
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "live_no_host"))?
        .to_owned();
    let is_tls = parsed.scheme().eq_ignore_ascii_case("https");
    if !is_tls && !is_local {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "live_insecure_transport",
        ));
    }
    let port = parsed
        .port_or_known_default()
        .unwrap_or(if is_tls { 443 } else { 80 });
    let mut target = parsed.clone();
    let headers = match dialect {
        ProviderDialect::GoogleGemini => {
            target.set_path(
                "/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent",
            );
            target.set_query(None);
            if !api_key.is_empty() {
                target.query_pairs_mut().append_pair("key", api_key);
            }
            Vec::new()
        }
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            let path = format!("{}/realtime", parsed.path().trim_end_matches('/'));
            target.set_path(&path);
            target.set_query(None);
            target.query_pairs_mut().append_pair("model", model);
            vec![
                ("Authorization".to_owned(), format!("Bearer {api_key}")),
                ("OpenAI-Beta".to_owned(), "realtime=v1".to_owned()),
            ]
        }
        ProviderDialect::Anthropic => {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "live_voice_unsupported_dialect",
            ));
        }
    };
    let path_and_query = match target.query() {
        Some(q) => format!("{}?{q}", target.path()),
        None => target.path().to_owned(),
    };
    Ok(LiveTarget {
        host,
        port,
        is_tls,
        path_and_query,
        headers,
    })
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
    // Keys rotate like every other request; a missing key never sends an empty credential.
    let api_key = keys.rotation().first().copied().unwrap_or("");
    if api_key.is_empty() && !crate::net::is_loopback_url(&provider.base_url) {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    let base = resolve_base_url(provider.dialect, &provider.base_url);
    crate::privacy_policy::require_secure_provider_url(&base, opts.allow_insecure_http)?;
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
            synthesize_gemini_tts(http, &base, api_key, clean_model, &prompt_text, voice_name).await
        }
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            synthesize_openai_tts(
                http,
                provider.dialect,
                &base,
                api_key,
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

async fn synthesize_gemini_tts(
    http: &reqwest::Client,
    base: &str,
    api_key: &str,
    clean_model: &str,
    clean_text: &str,
    voice_name: &str,
) -> BistreResult<Vec<u8>> {
    let model_slug = clean_model.strip_prefix("models/").unwrap_or(clean_model);
    let base = ProviderDialect::GoogleGemini.api_root(base);
    let url = format!("{base}/v1beta/models/{model_slug}:generateContent");
    let mut headers = reqwest::header::HeaderMap::new();
    headers.insert(
        reqwest::header::CONTENT_TYPE,
        reqwest::header::HeaderValue::from_static("application/json"),
    );
    apply_auth_header(ProviderDialect::GoogleGemini, api_key, &mut headers)?;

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
    let resp = http
        .post(&url)
        .headers(headers)
        .json(&body)
        .send()
        .await
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "tts_connect")
        })?;
    if !resp.status().is_success() {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            format!("tts_http_{}", resp.status().as_u16()),
        ));
    }
    let raw_json = crate::http_clients::read_body_capped(
        resp,
        MAX_TTS_AUDIO_BYTES.saturating_mul(2),
        BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "tts_read"),
        BistreError::with_detail(DiagnosticKey::InvalidInput, "tts_audio_too_large"),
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
    if raw.len() > MAX_TTS_AUDIO_BYTES {
        return Err(BistreError::with_detail(
            DiagnosticKey::InvalidInput,
            "tts_audio_too_large",
        ));
    }
    if mime.to_ascii_lowercase().contains("wav") || raw.starts_with(b"RIFF") {
        Ok(raw)
    } else {
        Ok(wrap_pcm16_as_wav(&raw, 24_000))
    }
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep TTS serialization pure and testable."
)]
async fn synthesize_openai_tts(
    http: &reqwest::Client,
    dialect: ProviderDialect,
    base: &str,
    api_key: &str,
    clean_model: &str,
    clean_text: &str,
    voice_name: &str,
    speech_opts: &SpeechOptions<'_>,
) -> BistreResult<Vec<u8>> {
    let options = speech_opts.audio;
    let url = format!("{base}/audio/speech");
    let mut headers = reqwest::header::HeaderMap::new();
    headers.insert(
        reqwest::header::CONTENT_TYPE,
        reqwest::header::HeaderValue::from_static("application/json"),
    );
    apply_auth_header(dialect, api_key, &mut headers)?;

    // `OpenRouter` returns `wav` for Gemini voices only; `pcm` (16-bit mono at the Chat
    // Completions rate) is served for every voice and is wrapped as WAV here.
    let openrouter = bistre_protocol::dialect::is_openrouter_base(base);
    let wire_fmt = if openrouter {
        "pcm"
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
    let resp = http
        .post(&url)
        .headers(headers)
        .json(&body)
        .send()
        .await
        .map_err(|_| {
            BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, "tts_connect")
        })?;
    if !resp.status().is_success() {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            format!("tts_http_{}", resp.status().as_u16()),
        ));
    }
    let bytes = crate::http_clients::read_body_capped(
        resp,
        MAX_TTS_AUDIO_BYTES,
        BistreError::with_detail(DiagnosticKey::ProviderStreamInterrupted, "tts_read"),
        BistreError::with_detail(DiagnosticKey::InvalidInput, "tts_audio_too_large"),
    )
    .await?;
    if wire_fmt == "pcm" {
        return Ok(wrap_pcm16_as_wav(
            &bytes,
            crate::media_wire::CHAT_AUDIO_RATE_HZ,
        ));
    }
    Ok(bytes)
}

#[cfg(test)]
#[path = "voice_tests.rs"]
mod tests;
