//! Authenticated STT HTTP transport (`/audio/transcriptions` and Gemini `:generateContent`)
//! with `KeyRing` failover, `ProviderAdvancedPrefs`, custom headers, explicit timeouts, and retries.

use bistre_protocol::ThinDeserialize;
use std::time::Duration;

use base64::Engine as _;
use bistre_platform::http_types::{CONTENT_TYPE, HeaderMap, HeaderValue};
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, ProviderDialect, ProviderProfile, StoredAttachment,
    UsageMetrics,
};
use bytes::Bytes;
use serde::{Deserialize, Serialize, de::DeserializeOwned};

use super::media_gen_http::{MediaHttpConfig, build_media_request, fail, key_attempt_slots};
use crate::credentials::{KeyRing, is_key_failover_status};

/// Per-attempt timeout for STT HTTP requests (`/audio/transcriptions` or Gemini audio).
const STT_REQUEST_TIMEOUT: Duration = Duration::from_mins(1);
/// Body-read deadline for an STT JSON response.
const STT_BODY_READ_TIMEOUT: Duration = Duration::from_secs(30);
/// Maximum STT JSON response payload (2 MiB).
const MAX_STT_RESPONSE_BYTES: usize = 2 * 1024 * 1024;
/// Maximum retry attempts after transient 5xx/429/transport errors on STT requests.
const MAX_STT_TRANSIENT_RETRIES: usize = 2;

/// Result of one STT HTTP call with optional provider-reported duration or token usage.
#[derive(Debug, Clone)]
pub(crate) struct TranscriptionResult {
    pub text: String,
    pub reported_seconds: Option<u64>,
    pub usage: UsageMetrics,
}

fn is_transient_stt_status(status: u16) -> bool {
    matches!(status, 429 | 500 | 502 | 503 | 504)
}

struct SttPayload<'a> {
    url: &'a str,
    base_url: &'a str,
    content_type: &'a HeaderValue,
    body: Bytes,
}

fn has_header_ctl(s: &str) -> bool {
    s.bytes().any(|b| b == b'\r' || b == b'\n' || b == 0)
}

fn validate_stt_mime(mime: &str) -> BistreResult<&str> {
    let trimmed = mime.trim();
    if trimmed.is_empty() || has_header_ctl(trimmed) || HeaderValue::from_str(trimmed).is_err() {
        return Err(fail(DiagnosticKey::InvalidInput, "stt_mime_invalid"));
    }
    Ok(trimmed)
}

enum SttSeconds {
    Int(u64),
    Float(f64),
}

impl<'de> Deserialize<'de> for SttSeconds {
    fn deserialize<D: serde::Deserializer<'de>>(deserializer: D) -> Result<Self, D::Error> {
        struct SttSecondsVisitor;
        impl serde::de::Visitor<'_> for SttSecondsVisitor {
            type Value = SttSeconds;

            fn expecting(&self, f: &mut core::fmt::Formatter<'_>) -> core::fmt::Result {
                f.write_str("a non-negative integer or floating-point number of seconds")
            }

            fn visit_u64<E: serde::de::Error>(self, v: u64) -> Result<Self::Value, E> {
                Ok(SttSeconds::Int(v))
            }

            fn visit_i64<E: serde::de::Error>(self, v: i64) -> Result<Self::Value, E> {
                match u64::try_from(v) {
                    Ok(u) => Ok(SttSeconds::Int(u)),
                    #[expect(
                        clippy::cast_precision_loss,
                        reason = "Negative signed seconds fall back to float representation matching serde untagged."
                    )]
                    Err(_) => Ok(SttSeconds::Float(v as f64)),
                }
            }

            fn visit_f64<E: serde::de::Error>(self, v: f64) -> Result<Self::Value, E> {
                Ok(SttSeconds::Float(v))
            }
        }
        deserializer.deserialize_any(SttSecondsVisitor)
    }
}

#[derive(ThinDeserialize)]
struct OpenAiSttUsage {
    seconds: Option<SttSeconds>,
    input_tokens: Option<u64>,
    output_tokens: Option<u64>,
}

#[derive(ThinDeserialize)]
struct OpenAiSttResponse {
    text: Option<String>,
    duration: Option<SttSeconds>,
    usage: Option<OpenAiSttUsage>,
}

#[derive(Serialize)]
struct GeminiSttInlineData<'a> {
    mime_type: &'a str,
    data: &'a str,
}

#[derive(Serialize)]
#[serde(untagged)]
enum GeminiSttPart<'a> {
    InlineData {
        inline_data: GeminiSttInlineData<'a>,
    },
    Text {
        text: &'static str,
    },
}

#[derive(Serialize)]
struct GeminiSttContent<'a> {
    role: &'static str,
    parts: [GeminiSttPart<'a>; 2],
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiSttThinkingConfig {
    thinking_budget: u32,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiSttGenConfig {
    thinking_config: GeminiSttThinkingConfig,
}

#[derive(Serialize)]
#[serde(rename_all = "camelCase")]
struct GeminiSttRequest<'a> {
    contents: [GeminiSttContent<'a>; 1],
    #[serde(skip_serializing_if = "Option::is_none")]
    generation_config: Option<GeminiSttGenConfig>,
}

#[derive(ThinDeserialize)]
#[thin_serde(rename_all = "camelCase")]
struct GeminiSttResponse {
    candidates: Option<Vec<GeminiSttCandidate>>,
    usage_metadata: Option<GeminiSttUsageMetadata>,
}

#[derive(ThinDeserialize)]
struct GeminiSttCandidate {
    content: Option<GeminiSttCandidateContent>,
}

#[derive(ThinDeserialize)]
struct GeminiSttCandidateContent {
    parts: Option<Vec<GeminiSttResponsePart>>,
}

#[derive(ThinDeserialize)]
struct GeminiSttResponsePart {
    thought: Option<bool>,
    text: Option<String>,
}

#[derive(ThinDeserialize)]
#[thin_serde(rename_all = "camelCase")]
struct GeminiSttUsageMetadata {
    prompt_token_count: Option<u64>,
    candidates_token_count: Option<u64>,
}

async fn read_stt_json_response<Resp: DeserializeOwned>(
    resp: bistre_platform::http_clients::HttpResponse,
) -> BistreResult<Resp> {
    let raw = tokio::time::timeout(
        STT_BODY_READ_TIMEOUT,
        bistre_platform::http_clients::read_body_capped(
            resp,
            MAX_STT_RESPONSE_BYTES,
            fail(DiagnosticKey::ProviderStreamInterrupted, "stt_read"),
            fail(DiagnosticKey::InvalidInput, "stt_response_too_large"),
        ),
    )
    .await
    .map_err(|_| fail(DiagnosticKey::ProviderStreamInterrupted, "stt_read_timeout"))??;
    let raw_text = std::str::from_utf8(&raw)
        .map_err(|_| fail(DiagnosticKey::ProviderRequestFailed, "stt_reply_unreadable"))?;
    serde_json::from_str(raw_text)
        .map_err(|_| fail(DiagnosticKey::ProviderRequestFailed, "stt_reply_unreadable"))
}

async fn send_stt_with_rotation_retry<Resp: DeserializeOwned>(
    client: &bistre_platform::http_clients::HttpClient,
    keys: &KeyRing,
    cfg: &MediaHttpConfig,
    payload: SttPayload<'_>,
) -> BistreResult<Resp> {
    let slots = key_attempt_slots(keys, payload.base_url)?;
    let mut last_err = fail(DiagnosticKey::ProviderRequestFailed, "stt_failed");
    for retry in 0..=MAX_STT_TRANSIENT_RETRIES {
        if retry > 0 {
            let delay_ms = if retry == 1 { 150 } else { 400 };
            tokio::time::sleep(Duration::from_millis(delay_ms)).await;
        }
        let mut should_retry = false;
        for (idx, key) in slots.iter().enumerate() {
            let mut headers = HeaderMap::new();
            headers.insert(CONTENT_TYPE, payload.content_type.clone());
            let target = build_media_request(payload.url, cfg, *key, &mut headers)?;
            let resp = match client
                .post(target)
                .headers(headers)
                .body(payload.body.clone())
                .timeout(STT_REQUEST_TIMEOUT)
                .send()
                .await
            {
                Ok(r) => r,
                Err(err) => {
                    tracing::warn!(%err, retry, "stt transcription connect failed");
                    last_err = fail(DiagnosticKey::ProviderRequestFailed, "stt_connect");
                    should_retry = true;
                    break;
                }
            };
            let status = resp.status().as_u16();
            if resp.status().is_success() {
                return read_stt_json_response(resp).await;
            }
            if is_key_failover_status(status) && idx + 1 < slots.len() {
                continue;
            }
            last_err = fail(
                DiagnosticKey::ProviderRequestFailed,
                format!("stt_http_{status}"),
            );
            should_retry = is_transient_stt_status(status);
            break;
        }
        if !should_retry {
            break;
        }
    }
    Err(last_err)
}

fn parse_positive_secs(val: Option<&SttSeconds>) -> Option<u64> {
    match val? {
        SttSeconds::Int(n) => (*n > 0).then_some(*n),
        SttSeconds::Float(f) if f.is_finite() && *f > 0.0 => {
            let rounded = format!("{:.0}", f.ceil());
            match rounded.parse::<u64>() {
                Ok(n) if n > 0 => Some(n),
                _ => None,
            }
        }
        SttSeconds::Float(_) => None,
    }
}

fn parse_openai_stt_usage(resp: &OpenAiSttResponse) -> (Option<u64>, UsageMetrics) {
    let mut usage = UsageMetrics::default();
    let Some(u) = resp.usage.as_ref() else {
        return (parse_positive_secs(resp.duration.as_ref()), usage);
    };
    let secs = parse_positive_secs(u.seconds.as_ref());
    usage.input_tokens = u.input_tokens.unwrap_or(0);
    usage.output_tokens = u.output_tokens.unwrap_or(0);
    (secs, usage)
}

fn extract_gemini_stt_text(resp: &GeminiSttResponse) -> Option<String> {
    let parts = resp
        .candidates
        .as_deref()?
        .first()?
        .content
        .as_ref()?
        .parts
        .as_deref()?;
    let mut combined = String::new();
    for part in parts {
        if part.thought == Some(true) {
            continue;
        }
        if let Some(t) = part.text.as_deref() {
            combined.push_str(t);
        }
    }
    (!combined.is_empty()).then_some(combined)
}

/// Transcribes audio via an `OpenAI`-compatible `/audio/transcriptions` endpoint using the
/// resolved `model`, `KeyRing` rotation, `ProviderAdvancedPrefs`, custom headers, and timeouts.
pub(super) async fn transcribe_openai_audio(
    client: &bistre_platform::http_clients::HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    att: &StoredAttachment,
    bytes: &[u8],
    cfg: &MediaHttpConfig,
) -> BistreResult<TranscriptionResult> {
    let clean_model = model.trim();
    if clean_model.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
    }
    if has_header_ctl(clean_model) {
        return Err(fail(DiagnosticKey::InvalidInput, "stt_model_invalid"));
    }
    let clean_mime = validate_stt_mime(&att.mime_type)?;
    let base = crate::credentials::resolve_base_url(cfg.dialect, &provider.base_url);
    let url = format!("{}/audio/transcriptions", base.trim_end_matches('/'));
    let boundary = format!("bistre_stt_{}", uuid::Uuid::now_v7().simple());
    let mut body = Vec::with_capacity(bytes.len().saturating_add(512));
    body.extend_from_slice(format!("--{boundary}\r\n").as_bytes());
    body.extend_from_slice(
        format!(
            "Content-Disposition: form-data; name=\"model\"\r\n\r\n{clean_model}\r\n--{boundary}\r\n"
        )
        .as_bytes(),
    );
    let safe_name: String = att
        .name
        .chars()
        .filter(|c| c.is_ascii_alphanumeric() || matches!(c, '.' | '_' | '-'))
        .take(64)
        .collect();
    let filename = if safe_name.is_empty() {
        "audio.wav".to_owned()
    } else {
        safe_name
    };
    body.extend_from_slice(
        format!("Content-Disposition: form-data; name=\"file\"; filename=\"{filename}\"\r\n")
            .as_bytes(),
    );
    body.extend_from_slice(format!("Content-Type: {clean_mime}\r\n\r\n").as_bytes());
    body.extend_from_slice(bytes);
    body.extend_from_slice(format!("\r\n--{boundary}--\r\n").as_bytes());
    let ct = HeaderValue::from_str(&format!("multipart/form-data; boundary={boundary}"))
        .map_err(|_| fail(DiagnosticKey::InvalidInput, "stt_content_type_invalid"))?;
    let resp: OpenAiSttResponse = send_stt_with_rotation_retry(
        client,
        keys,
        cfg,
        SttPayload {
            url: &url,
            base_url: &provider.base_url,
            content_type: &ct,
            body: Bytes::from(body),
        },
    )
    .await?;
    let (reported_seconds, usage) = parse_openai_stt_usage(&resp);
    let text = resp
        .text
        .ok_or_else(|| fail(DiagnosticKey::ProviderRequestFailed, "stt_empty_text"))?;
    Ok(TranscriptionResult {
        text,
        reported_seconds,
        usage,
    })
}

async fn send_gemini_stt(
    client: &bistre_platform::http_clients::HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    cfg: &MediaHttpConfig,
    url: &str,
    mime_type: &str,
    b64: &str,
    disable_thinking: bool,
) -> BistreResult<GeminiSttResponse> {
    let payload = GeminiSttRequest {
        contents: [GeminiSttContent {
            role: "user",
            parts: [
                GeminiSttPart::InlineData {
                    inline_data: GeminiSttInlineData {
                        mime_type,
                        data: b64,
                    },
                },
                GeminiSttPart::Text {
                    text: "Transcribe the spoken audio verbatim. Output only the transcript.",
                },
            ],
        }],
        generation_config: disable_thinking.then_some(GeminiSttGenConfig {
            thinking_config: GeminiSttThinkingConfig { thinking_budget: 0 },
        }),
    };
    let body = serde_json::to_vec(&payload)
        .map_err(|_| fail(DiagnosticKey::InternalError, "stt_encode"))?;
    let ct = HeaderValue::from_static("application/json");
    send_stt_with_rotation_retry(
        client,
        keys,
        cfg,
        SttPayload {
            url,
            base_url: &provider.base_url,
            content_type: &ct,
            body: Bytes::from(body),
        },
    )
    .await
}

/// Transcribes audio via Google Gemini `:generateContent` with `KeyRing` rotation and timeouts.
pub(super) async fn transcribe_gemini_audio(
    client: &bistre_platform::http_clients::HttpClient,
    provider: &ProviderProfile,
    keys: &KeyRing,
    model: &str,
    att: &StoredAttachment,
    bytes: &[u8],
    cfg: &MediaHttpConfig,
) -> BistreResult<TranscriptionResult> {
    let clean_model = model.trim().strip_prefix("models/").unwrap_or(model.trim());
    if clean_model.is_empty() {
        return Err(BistreError::new(DiagnosticKey::ProviderModelRequired));
    }
    if has_header_ctl(clean_model)
        || clean_model
            .bytes()
            .any(|b| b.is_ascii_whitespace() || matches!(b, b'/' | b'\\' | b'?' | b'#'))
    {
        return Err(fail(DiagnosticKey::InvalidInput, "stt_model_invalid"));
    }
    let clean_mime = validate_stt_mime(&att.mime_type)?;
    let resolved =
        crate::credentials::resolve_base_url(ProviderDialect::GoogleGemini, &provider.base_url);
    let base = ProviderDialect::GoogleGemini.api_root(&resolved);
    let url = format!("{base}/v1beta/models/{clean_model}:generateContent");
    let b64 = if bytes.len() > 16 * 1024 {
        let owned = bytes.to_vec();
        crate::off_worker::blocking(move || {
            Ok(base64::engine::general_purpose::STANDARD.encode(owned))
        })
        .await?
    } else {
        base64::engine::general_purpose::STANDARD.encode(bytes)
    };
    let resp =
        match send_gemini_stt(client, provider, keys, cfg, &url, clean_mime, &b64, true).await {
            Ok(r) => r,
            Err(err) if err.detail_code.as_deref() == Some("stt_http_400") => {
                tracing::debug!(
                    model = clean_model,
                    "gemini stt rejected thinkingBudget=0; retrying without thinkingConfig"
                );
                send_gemini_stt(client, provider, keys, cfg, &url, clean_mime, &b64, false).await?
            }
            Err(err) => return Err(err),
        };
    let text = extract_gemini_stt_text(&resp)
        .ok_or_else(|| fail(DiagnosticKey::ProviderRequestFailed, "stt_empty_text"))?;
    let mut usage = UsageMetrics::default();
    if let Some(meta) = resp.usage_metadata {
        usage.input_tokens = meta.prompt_token_count.unwrap_or(0);
        usage.output_tokens = meta.candidates_token_count.unwrap_or(0);
    }
    Ok(TranscriptionResult {
        text,
        reported_seconds: None,
        usage,
    })
}

fn reserve_voice_spend(
    storage: &std::sync::Arc<bistre_storage::StorageHandle>,
    profile: &ProviderProfile,
    model_id: &str,
    estimate: Option<bistre_protocol::MoneyMicros>,
) -> BistreResult<
    Option<(
        crate::wallet::SpendReservation,
        bistre_protocol::MoneyMicros,
    )>,
> {
    if bistre_platform::net::is_loopback_url(&profile.base_url) {
        return Ok(None);
    }
    let settings = super::stt_billing::load_wallet_settings(storage)?;
    if estimate.is_none() && settings.wallet_daily_ceiling_micros.is_some() {
        return Err(crate::tool_spill::err_price_unknown("price_unknown"));
    }
    let reserved = estimate.unwrap_or(bistre_protocol::MoneyMicros::ZERO);
    let reservation = crate::wallet::SpendReservation::reserve_with_chat_cap(
        storage,
        None,
        profile.id.clone(),
        model_id.to_owned(),
        reserved,
        settings.wallet_daily_ceiling_micros,
        crate::engine_runs::utc_day_start_unix_ms(),
        None,
        bistre_protocol::SpendPurpose::Voice,
    )
    .map_err(super::stt_billing::map_wallet_reserve_err)?;
    Ok(Some((reservation, reserved)))
}

/// Reserves Wallet Shield budget for a Live Voice session (`SpendPurpose::Voice`).
pub(crate) fn reserve_live_voice_billing(
    storage: &std::sync::Arc<bistre_storage::StorageHandle>,
    profile: &ProviderProfile,
    model_id: &str,
    rates: Option<crate::registry::ModelRates>,
    system_prompt: &str,
) -> BistreResult<Option<super::stt_billing::LiveVoiceBilling>> {
    let sys_tokens = crate::compaction::estimate_tokens_for_model(system_prompt, Some(model_id));
    let init_usage = UsageMetrics {
        input_tokens: sys_tokens,
        ..UsageMetrics::default()
    };
    let estimate = rates
        .as_ref()
        .and_then(|r| r.cost_for_dialect(profile.dialect, &init_usage));
    let Some((reservation, reserved)) = reserve_voice_spend(storage, profile, model_id, estimate)?
    else {
        return Ok(None);
    };
    let daily_ceiling =
        super::stt_billing::load_wallet_settings(storage)?.wallet_daily_ceiling_micros;
    Ok(Some(
        super::stt_billing::LiveVoiceBilling::new(reservation, profile.dialect, rates, sys_tokens)
            .with_daily_ceiling(std::sync::Arc::clone(storage), daily_ceiling, reserved),
    ))
}

/// Reserves Wallet Shield budget for Read Aloud TTS using audio-character/duration rates.
pub(crate) fn reserve_tts_billing(
    storage: &std::sync::Arc<bistre_storage::StorageHandle>,
    profile: &ProviderProfile,
    model_id: &str,
    rates: Option<&crate::registry::ModelRates>,
    input_text: &str,
) -> BistreResult<
    Option<(
        crate::wallet::SpendReservation,
        bistre_protocol::MoneyMicros,
    )>,
> {
    let estimate =
        rates.and_then(|r| crate::voice::estimate_tts_cost_micros(profile.dialect, r, input_text));
    reserve_voice_spend(storage, profile, model_id, estimate)
}
