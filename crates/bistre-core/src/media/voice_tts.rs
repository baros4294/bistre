//! HTTP transport, key-rotation retry, and Gemini / `OpenAI` wire codecs for Live TTS synthesis.

use bistre_protocol::ThinDeserialize;
use std::borrow::Cow;
use std::time::Duration;

use base64::Engine as _;
use bistre_protocol::{BistreError, BistreResult, DiagnosticKey, ProviderDialect, ProviderProfile};
use serde::Serialize;

use super::media_gen_http::{MediaHttpConfig, build_media_request, key_attempt_slots};
use super::pcm_audio::{parse_pcm_sample_rate_hz, wrap_pcm16_as_wav};
use super::voice::{MAX_TTS_AUDIO_BYTES, SpeechOptions};
use crate::credentials::{KeyRing, is_key_failover_status};
use crate::http_types::{CONTENT_TYPE, HeaderMap, HeaderValue};

/// Per-attempt HTTP request timeout for TTS synthesis.
const TTS_REQUEST_TIMEOUT: Duration = Duration::from_mins(1);
/// Body-read timeout for a TTS audio stream.
const TTS_BODY_READ_TIMEOUT: Duration = Duration::from_mins(1);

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
            .map_err(|err| {
                tracing::debug!(%err, "tts request send failed");
                let detail = if err.is_timeout() {
                    "tts_connect_timeout"
                } else {
                    "tts_connect"
                };
                crate::tool_spill::err_provider(detail)
            })?;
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

#[derive(ThinDeserialize)]
struct GeminiTtsResponse<'a> {
    #[thin_serde(borrow)]
    candidates: Option<Vec<GeminiTtsCandidate<'a>>>,
}

#[derive(ThinDeserialize)]
struct GeminiTtsCandidate<'a> {
    #[thin_serde(borrow)]
    content: Option<GeminiTtsResponseContent<'a>>,
}

#[derive(ThinDeserialize)]
struct GeminiTtsResponseContent<'a> {
    #[thin_serde(borrow)]
    parts: Option<Vec<GeminiTtsResponsePart<'a>>>,
}

#[derive(ThinDeserialize)]
struct GeminiTtsResponsePart<'a> {
    #[thin_serde(rename = "inlineData", alias = "inline_data", borrow)]
    inline_data: Option<GeminiTtsInlineData<'a>>,
}

#[derive(ThinDeserialize)]
struct GeminiTtsInlineData<'a> {
    #[thin_serde(borrow)]
    data: Option<Cow<'a, str>>,
    #[thin_serde(rename = "mimeType", alias = "mime_type", borrow)]
    mime_type: Option<Cow<'a, str>>,
}

#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep Gemini TTS serialization pure and testable."
)]
pub(super) async fn synthesize_gemini_tts(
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
    let raw_text = std::str::from_utf8(&raw_json).map_err(|err| {
        tracing::debug!(%err, "gemini tts response is not utf-8");
        crate::tool_spill::err_stream("tts_json")
    })?;
    let payload: GeminiTtsResponse<'_> = serde_json::from_str(raw_text).map_err(|err| {
        tracing::debug!(%err, "gemini tts response failed json decode");
        crate::tool_spill::err_stream("tts_json")
    })?;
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
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .ok_or_else(|| crate::tool_spill::err_provider("tts_no_data"))?;
    let mime = inline
        .mime_type
        .as_deref()
        .unwrap_or("audio/L16;rate=24000");
    let raw = base64::engine::general_purpose::STANDARD
        .decode(b64)
        .map_err(|err| {
            tracing::debug!(%err, "gemini tts base64 decode failed");
            crate::tool_spill::err_provider("tts_b64")
        })?;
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
pub(super) struct OpenAiTtsBody<'a> {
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

pub(super) fn build_openai_tts_body<'a>(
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
pub(super) async fn synthesize_openai_tts(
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

pub(super) fn validate_tts_payload(
    bytes: &[u8],
    wire_fmt: &str,
    require_pcm_wav: bool,
) -> BistreResult<()> {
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
