//! Live Voice WebSocket target construction (Gemini `x-goog-api-key` & ephemeral tokens,
//! `OpenAI` Realtime GA) and inbound JSON protocol event decoding (`D3-2`, `A-056`, `A-091`).

use base64::Engine as _;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, EngineEvent, ProviderDialect, UsageMetrics,
};
use serde_json::Value;
use tokio::sync::broadcast;

use super::live_voice::LiveStreamState;
use super::pcm_audio::{DEFAULT_PCM_SAMPLE_RATE_HZ, parse_pcm_sample_rate_hz};
use super::stt_billing::LiveVoiceBilling;
use crate::credentials::resolve_base_url;
use crate::custom_headers::CustomHeader;
use crate::events::emit;
use crate::providers::AuthMode;

/// Where and how a live-voice `WebSocket` connects (redacts query credentials and auth headers).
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

/// Builds the live-voice `WebSocket` target (refusing plaintext `ws://` for non-loopback hosts).
///
/// Gemini Live (`A-056`):
/// - Ephemeral tokens (`auth_tokens/...`) connect to `BidiGenerateContentConstrained` with an
///   `Authorization: Token <token>` header.
/// - Standard API keys connect to `BidiGenerateContent` with the `x-goog-api-key` upgrade header
///   so credentials never appear in URL query logs (callers needing `?key=` can pass
///   `AuthMode::Query` via [`live_ws_target_with_auth`]).
pub fn live_ws_target(
    dialect: ProviderDialect,
    base_url: &str,
    model: &str,
    api_key: &str,
) -> BistreResult<LiveTarget> {
    live_ws_target_with_auth(
        dialect,
        base_url,
        model,
        api_key,
        AuthMode::Native,
        &[],
        false,
    )
}

/// Builds a live-voice `WebSocket` target honoring `AuthMode`, custom headers, and HTTPS opt-in.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable live target parameters keep transport auth pure and testable."
)]
pub(crate) fn live_ws_target_with_auth(
    dialect: ProviderDialect,
    base_url: &str,
    model: &str,
    api_key: &str,
    auth_mode: AuthMode,
    extra_headers: &[CustomHeader],
    allow_insecure_http: bool,
) -> BistreResult<LiveTarget> {
    let base = resolve_base_url(dialect, base_url);
    let parsed = reqwest::Url::parse(&base).map_err(|_| {
        BistreError::with_detail(DiagnosticKey::InvalidInput, "live_invalid_base_url")
    })?;
    let is_local = crate::net::is_loopback_url(parsed.as_str());
    let clean_key = crate::credentials::sanitize_secret(api_key);
    if clean_key.is_empty() && !is_local {
        return Err(BistreError::new(DiagnosticKey::ProviderNotConfigured));
    }
    let host = parsed
        .host_str()
        .ok_or_else(|| BistreError::with_detail(DiagnosticKey::InvalidInput, "live_no_host"))?
        .to_owned();
    let is_tls = parsed.scheme().eq_ignore_ascii_case("https");
    if !is_tls && !is_local && !allow_insecure_http {
        return Err(BistreError::with_detail(
            DiagnosticKey::ProviderRequestFailed,
            "live_insecure_transport",
        ));
    }
    let port = parsed
        .port_or_known_default()
        .unwrap_or(if is_tls { 443 } else { 80 });
    let mut target = parsed.clone();
    let mut headers = match dialect {
        ProviderDialect::GoogleGemini => build_gemini_live_auth(&mut target, &clean_key, auth_mode),
        ProviderDialect::OpenAi | ProviderDialect::CustomOpenAi => {
            let path = format!("{}/realtime", parsed.path().trim_end_matches('/'));
            target.set_path(&path);
            target.set_query(None);
            target.query_pairs_mut().append_pair("model", model);
            if clean_key.is_empty() {
                Vec::new()
            } else if auth_mode == AuthMode::Query {
                target.query_pairs_mut().append_pair("key", &clean_key);
                Vec::new()
            } else {
                // OpenAI Realtime GA authenticates with Bearer alone (no beta header).
                vec![("Authorization".to_owned(), format!("Bearer {clean_key}"))]
            }
        }
        ProviderDialect::Anthropic => {
            return Err(BistreError::with_detail(
                DiagnosticKey::ProviderRequestFailed,
                "live_voice_unsupported_dialect",
            ));
        }
    };
    for custom in extra_headers {
        if let Ok(val) = custom.value().to_str() {
            headers.push((custom.name().as_str().to_owned(), val.to_owned()));
        }
    }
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

fn build_gemini_live_auth(
    target: &mut reqwest::Url,
    clean_key: &str,
    auth_mode: AuthMode,
) -> Vec<(String, String)> {
    target.set_query(None);
    if clean_key.starts_with("auth_tokens/") {
        target.set_path(
            "/ws/google.ai.generativelanguage.v1alpha.GenerativeService.BidiGenerateContentConstrained",
        );
        return vec![("Authorization".to_owned(), format!("Token {clean_key}"))];
    }
    target
        .set_path("/ws/google.ai.generativelanguage.v1beta.GenerativeService.BidiGenerateContent");
    if clean_key.is_empty() {
        return Vec::new();
    }
    match auth_mode {
        AuthMode::Native => vec![("x-goog-api-key".to_owned(), clean_key.to_owned())],
        AuthMode::Bearer => vec![("Authorization".to_owned(), format!("Bearer {clean_key}"))],
        AuthMode::Query => {
            target.query_pairs_mut().append_pair("key", clean_key);
            Vec::new()
        }
    }
}

/// Dispatches a parsed inbound Live Voice JSON frame to the dialect handler.
pub(crate) fn handle_live_server_json(
    session_id: &str,
    dialect: ProviderDialect,
    val: &Value,
    state: &mut LiveStreamState,
    events_tx: &broadcast::Sender<EngineEvent>,
    billing: Option<&mut LiveVoiceBilling>,
) {
    if dialect == ProviderDialect::GoogleGemini {
        handle_gemini_live_json(session_id, val, state, events_tx, billing);
    } else {
        handle_openai_live_json(session_id, val, state, events_tx, billing);
    }
}

fn emit_transcript(
    events_tx: &broadcast::Sender<EngineEvent>,
    session_id: &str,
    role: &str,
    text: &str,
    is_final: bool,
) {
    if text.is_empty() {
        return;
    }
    emit(
        events_tx,
        EngineEvent::LiveVoiceTranscript {
            session_id: session_id.to_owned(),
            role: role.to_owned(),
            text: text.to_owned(),
            is_final,
        },
    );
}

pub(crate) fn handle_gemini_live_json(
    session_id: &str,
    val: &Value,
    state: &mut LiveStreamState,
    events_tx: &broadcast::Sender<EngineEvent>,
    mut billing: Option<&mut LiveVoiceBilling>,
) {
    if let Some(err_obj) = val.get("error") {
        let msg = err_obj
            .get("message")
            .and_then(Value::as_str)
            .unwrap_or("live_server_error");
        state.fatal_error = Some(format!("live_error;reason={msg}"));
        return;
    }
    if let Some(meta) = val.get("usageMetadata")
        && let Some(b) = billing.as_deref_mut()
    {
        b.record_reported_usage(&UsageMetrics {
            input_tokens: meta
                .get("promptTokenCount")
                .and_then(Value::as_u64)
                .unwrap_or(0),
            output_tokens: meta
                .get("candidatesTokenCount")
                .and_then(Value::as_u64)
                .unwrap_or(0),
            ..UsageMetrics::default()
        });
    }
    let Some(sc) = val.get("serverContent") else {
        return;
    };
    if sc.get("interrupted").and_then(Value::as_bool) == Some(true) {
        state.on_barge_in(session_id, false, events_tx);
    }
    if let Some(t) = sc
        .pointer("/inputTranscription/text")
        .and_then(Value::as_str)
    {
        emit_transcript(events_tx, session_id, "user", t, false);
    }
    if let Some(t) = sc
        .pointer("/outputTranscription/text")
        .and_then(Value::as_str)
    {
        emit_transcript(events_tx, session_id, "assistant", t, false);
    }
    if let Some(parts) = sc.pointer("/modelTurn/parts").and_then(Value::as_array) {
        for part in parts {
            if let Some(text) = part.get("text").and_then(Value::as_str) {
                emit_transcript(events_tx, session_id, "assistant", text, false);
            }
            if let Some(inline) = part.get("inlineData")
                && let Some(data) = inline.get("data").and_then(Value::as_str)
                && let Ok(raw) = base64::engine::general_purpose::STANDARD.decode(data)
            {
                let mime = inline
                    .get("mimeType")
                    .and_then(Value::as_str)
                    .unwrap_or("audio/pcm;rate=24000");
                let rate = parse_pcm_sample_rate_hz(mime);
                state.push_audio(session_id, &raw, rate, events_tx, billing.as_deref_mut());
            }
        }
    }
    if sc.get("turnComplete").and_then(Value::as_bool) == Some(true) {
        state.flush_turn_done(session_id, events_tx);
    }
}

fn record_openai_response_usage(val: &Value, billing: Option<&mut LiveVoiceBilling>) {
    if let Some(u) = val.pointer("/response/usage")
        && let Some(b) = billing
    {
        let in_tok = u.get("input_tokens").and_then(Value::as_u64).unwrap_or(0);
        let in_audio = u
            .pointer("/input_token_details/audio_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let in_cached = u
            .pointer("/input_token_details/cached_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        let out_tok = u.get("output_tokens").and_then(Value::as_u64).unwrap_or(0);
        let out_audio = u
            .pointer("/output_token_details/audio_tokens")
            .and_then(Value::as_u64)
            .unwrap_or(0);
        b.record_reported_usage(&UsageMetrics {
            input_tokens: in_tok.max(in_audio),
            cached_input_tokens: in_cached,
            output_tokens: out_tok.max(out_audio),
            output_audio_tokens: out_audio,
            ..UsageMetrics::default()
        });
    }
}

fn emit_openai_added_item(
    session_id: &str,
    val: &Value,
    events_tx: &broadcast::Sender<EngineEvent>,
) {
    let Some(item) = val.get("item") else {
        return;
    };
    let Some(role) = item.get("role").and_then(Value::as_str) else {
        return;
    };
    if !matches!(role, "user" | "assistant") {
        return;
    }
    let Some(parts) = item.get("content").and_then(Value::as_array) else {
        return;
    };
    for part in parts {
        let text = part
            .get("transcript")
            .or_else(|| part.get("text"))
            .and_then(Value::as_str);
        if let Some(t) = text {
            emit_transcript(events_tx, session_id, role, t, true);
        }
    }
}

pub(crate) fn handle_openai_live_json(
    session_id: &str,
    val: &Value,
    state: &mut LiveStreamState,
    events_tx: &broadcast::Sender<EngineEvent>,
    billing: Option<&mut LiveVoiceBilling>,
) {
    let kind = val.get("type").and_then(Value::as_str).unwrap_or("");
    match kind {
        "response.output_audio.delta" | "response.audio.delta" => {
            if let Some(delta) = val.get("delta").and_then(Value::as_str)
                && let Ok(raw) = base64::engine::general_purpose::STANDARD.decode(delta)
            {
                state.push_audio(
                    session_id,
                    &raw,
                    DEFAULT_PCM_SAMPLE_RATE_HZ,
                    events_tx,
                    billing,
                );
            }
        }
        "response.output_audio.done" | "response.audio.done" => {
            state.flush_turn_done(session_id, events_tx);
        }
        "response.done" => {
            record_openai_response_usage(val, billing);
            state.flush_turn_done(session_id, events_tx);
        }
        "response.output_audio_transcript.delta"
        | "response.audio_transcript.delta"
        | "response.output_text.delta"
        | "response.text.delta" => {
            if let Some(delta) = val.get("delta").and_then(Value::as_str) {
                emit_transcript(events_tx, session_id, "assistant", delta, false);
            }
        }
        "response.output_audio_transcript.done" | "response.output_text.done" => {
            if let Some(text) = val
                .get("transcript")
                .or_else(|| val.get("text"))
                .and_then(Value::as_str)
            {
                emit_transcript(events_tx, session_id, "assistant", text, true);
            }
        }
        "conversation.item.input_audio_transcription.completed" => {
            if let Some(text) = val.get("transcript").and_then(Value::as_str) {
                emit_transcript(events_tx, session_id, "user", text, true);
            }
        }
        "conversation.item.added" => emit_openai_added_item(session_id, val, events_tx),
        "input_audio_buffer.speech_started" => state.on_barge_in(session_id, true, events_tx),
        "error" => {
            let code = val
                .pointer("/error/code")
                .and_then(Value::as_str)
                .unwrap_or("live_server_error");
            let msg = val
                .pointer("/error/message")
                .and_then(Value::as_str)
                .unwrap_or(code);
            state.fatal_error = Some(format!("live_error:{code};reason={msg}"));
        }
        _ => {}
    }
}
