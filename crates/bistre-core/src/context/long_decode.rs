//! Long-decode continuation (Gemini client-side loop) and server-side background stream
//! resumption (`OpenAI` Responses `starting_after`, Gemini Interactions `last_event_id`).
//!
//! Reference: Google AI Studio Long Decode documentation (`client-side-loop`):
//! - When a foreground hop reaches its single-request token ceiling while output remains,
//!   Gemini finishes with `finishReason: "CONTINUATION"` (classic `generateContent`) or
//!   `status: "requires_continuation"` (Interactions) and emits an opaque `continuationToken` /
//!   `continuation_token`.
//! - The client resends the exact frozen baseline payload (`contents`/`input`, system prompt,
//!   tools, `generationConfig`/`generation_config`) with the continuation token attached,
//!   never appending partial text or synthetic "please continue" user turns.
//! - Text, thinking, thought signatures, tool calls, grounding, and usage are merged across
//!   hops up to [`MAX_CONTINUATION_HOPS`].

use bistre_protocol::ProviderDialect;
use reqwest::header::{ACCEPT, HeaderMap, HeaderValue};
use serde_json::Value;

use crate::providers::{AuthMode, WireRequest};
use crate::wire_stream::StreamOutcome;

/// Hard upper bound on sequential Gemini client-side continuation hops for one reply.
pub(crate) const MAX_CONTINUATION_HOPS: usize = 16;

/// Maximum bounded GET SSE reconnect attempts for a dropped `background: true` stream.
const MAX_BACKGROUND_RESUMES: usize = 2;

/// Extracts an opaque Gemini continuation token from a `generateContent` or Interactions frame.
#[must_use]
pub(crate) fn extract_gemini_continuation_token(val: &Value) -> Option<String> {
    val.pointer("/candidates/0/continuationToken")
        .or_else(|| val.pointer("/candidates/0/continuation_token"))
        .or_else(|| val.pointer("/interaction/continuation_token"))
        .or_else(|| val.pointer("/interaction/continuationToken"))
        .or_else(|| val.get("continuationToken"))
        .or_else(|| val.get("continuation_token"))
        .and_then(Value::as_str)
        .map(str::trim)
        .filter(|s| !s.is_empty())
        .map(ToOwned::to_owned)
}

/// Returns `true` when a Gemini frame signals `CONTINUATION` / `requires_continuation`.
#[must_use]
pub(crate) fn is_gemini_continuation_frame(val: &Value) -> bool {
    if val
        .pointer("/candidates/0/finishReason")
        .and_then(Value::as_str)
        .is_some_and(|r| r.eq_ignore_ascii_case("CONTINUATION"))
    {
        return true;
    }
    if val
        .pointer("/interaction/status")
        .or_else(|| val.get("status"))
        .and_then(Value::as_str)
        .is_some_and(|s| s.eq_ignore_ascii_case("requires_continuation"))
    {
        return true;
    }
    val.get("event_type")
        .and_then(Value::as_str)
        .is_some_and(|e| e == "interaction.requires_continuation")
}

/// Clones the frozen baseline Gemini request and attaches `continuation_token` for the next
/// client-side hop (never modifying `contents`/`input`, system instruction, or tools).
#[must_use]
pub(crate) fn build_continuation_hop_request(
    baseline: &WireRequest,
    token: &str,
    previous_interaction_id: Option<&str>,
    store: bool,
) -> WireRequest {
    let mut hop = baseline.clone();
    hop.fallback = None;
    if let Some(obj) = hop.body.as_mut().and_then(Value::as_object_mut) {
        let is_interactions = obj.contains_key("input");
        if is_interactions {
            obj.insert(
                "continuation_token".to_owned(),
                Value::String(token.to_owned()),
            );
            if store && let Some(prev_id) = previous_interaction_id {
                obj.insert(
                    "previous_interaction_id".to_owned(),
                    Value::String(prev_id.to_owned()),
                );
            }
        } else {
            obj.insert(
                "continuationToken".to_owned(),
                Value::String(token.to_owned()),
            );
        }
    }
    hop
}

/// Merges a subsequent Gemini continuation hop into the accumulated [`StreamOutcome`].
pub(crate) fn merge_hop_outcome(acc: &mut StreamOutcome, hop: StreamOutcome) {
    acc.full_text.push_str(&hop.full_text);
    acc.thinking_text.push_str(&hop.thinking_text);
    acc.thinking_duration_ms = acc
        .thinking_duration_ms
        .saturating_add(hop.thinking_duration_ms);
    acc.reasoning_blocks.extend(hop.reasoning_blocks);
    acc.tool_calls.extend(hop.tool_calls);
    if hop.provider_response_id.is_some() {
        acc.provider_response_id = hop.provider_response_id;
    }
    acc.cancelled |= hop.cancelled;
    acc.interrupted = hop.interrupted;
    acc.finish = hop.finish;
    acc.error_reason = hop.error_reason;
    acc.notices.extend(hop.notices);
    acc.grounding.extend(hop.grounding);
    acc.media.extend(hop.media);
    acc.usage.input_tokens = acc
        .usage
        .input_tokens
        .saturating_add(hop.usage.input_tokens);
    acc.usage.output_tokens = acc
        .usage
        .output_tokens
        .saturating_add(hop.usage.output_tokens);
    acc.usage.cached_input_tokens = acc
        .usage
        .cached_input_tokens
        .saturating_add(hop.usage.cached_input_tokens);
    acc.usage.cache_creation_input_tokens = acc
        .usage
        .cache_creation_input_tokens
        .saturating_add(hop.usage.cache_creation_input_tokens);
    acc.usage.reasoning_tokens = acc
        .usage
        .reasoning_tokens
        .saturating_add(hop.usage.reasoning_tokens);
    acc.usage.web_searches = acc
        .usage
        .web_searches
        .saturating_add(hop.usage.web_searches);
    acc.usage.code_sessions = acc
        .usage
        .code_sessions
        .saturating_add(hop.usage.code_sessions);
    acc.usage.output_image_tokens = acc
        .usage
        .output_image_tokens
        .saturating_add(hop.usage.output_image_tokens);
    acc.usage.output_audio_tokens = acc
        .usage
        .output_audio_tokens
        .saturating_add(hop.usage.output_audio_tokens);
    acc.elapsed_ms = acc.elapsed_ms.saturating_add(hop.elapsed_ms);
    acc.decode_ms = acc.decode_ms.saturating_add(hop.decode_ms);
    acc.visible_decode_ms = acc.visible_decode_ms.saturating_add(hop.visible_decode_ms);
    acc.output_chunks = acc.output_chunks.saturating_add(hop.output_chunks);
    acc.visible_chunks = acc.visible_chunks.saturating_add(hop.visible_chunks);
    acc.continuation_token = hop.continuation_token;
}

/// Builds a GET SSE resume request for a server-side `background: true` response/interaction.
#[must_use]
pub(crate) fn build_background_resume_request(
    dialect: ProviderDialect,
    base: &str,
    auth: AuthMode,
    server_id: &str,
    last_event_id: Option<&str>,
    last_seq: Option<u64>,
) -> Option<WireRequest> {
    let root = dialect.api_root(base).trim_end_matches('/');
    let url = match dialect {
        ProviderDialect::OpenAi => {
            if let Some(seq) = last_seq {
                format!("{root}/responses/{server_id}?stream=true&starting_after={seq}")
            } else {
                format!("{root}/responses/{server_id}?stream=true")
            }
        }
        ProviderDialect::GoogleGemini => {
            if let Some(ev) = last_event_id.filter(|s| !s.is_empty()) {
                format!("{root}/v1beta/interactions/{server_id}?stream=true&last_event_id={ev}")
            } else {
                format!("{root}/v1beta/interactions/{server_id}?stream=true")
            }
        }
        ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => return None,
    };
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT, HeaderValue::from_static("text/event-stream"));
    Some(WireRequest {
        dialect,
        method: reqwest::Method::GET,
        url,
        headers,
        body: None,
        auth,
        allow_insecure_http: false,
        fallback: None,
    })
}

/// Runs sequential Gemini client-side continuation hops while the provider returns
/// `FinishKind::Continuation` with an opaque `continuation_token` (up to [`MAX_CONTINUATION_HOPS`]).
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep continuation streaming cancel-safe and stateless."
)]
pub(crate) async fn run_gemini_continuation_hops<F, T>(
    client: &reqwest::Client,
    baseline_wire: &WireRequest,
    keys: &crate::credentials::KeyRing,
    store_server_state: bool,
    cancel_flag: &std::sync::atomic::AtomicBool,
    acc: &mut StreamOutcome,
    on_delta: &mut F,
    on_thinking: &mut T,
) where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    use std::sync::atomic::Ordering;
    let mut hops = 0_usize;
    while !acc.cancelled
        && !acc.interrupted
        && acc.finish == Some(crate::finish::FinishKind::Continuation)
        && hops < MAX_CONTINUATION_HOPS
        && let Some(token) = acc.continuation_token.take()
    {
        hops += 1;
        let hop_wire = build_continuation_hop_request(
            baseline_wire,
            &token,
            acc.provider_response_id.as_deref(),
            store_server_state,
        );
        let mut hop_state = crate::wire_stream::StreamState::default();
        hop_state.started_at = Some(std::time::Instant::now());
        let hop_disp = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => None,
            r = crate::providers::dispatch(client, hop_wire, keys, &mut hop_state.out.notices) => Some(r),
        };
        let Some(Ok(mut hop_resp)) = hop_disp else {
            acc.interrupted = !cancel_flag.load(Ordering::SeqCst);
            acc.cancelled = cancel_flag.load(Ordering::SeqCst);
            break;
        };
        let mut hop_sse = crate::sse::SseFramer::new();
        let mut hop_received = false;
        loop {
            if cancel_flag.load(Ordering::SeqCst) {
                hop_state.out.cancelled = true;
                break;
            }
            let idle = if hop_received {
                crate::sse::STREAMING_LINE_TIMEOUT
            } else {
                crate::sse::INITIAL_LINE_TIMEOUT
            };
            let waited = tokio::select! {
                biased;
                () = crate::providers::until_cancelled(cancel_flag) => None,
                r = tokio::time::timeout(idle, hop_resp.chunk()) => Some(r),
            };
            let Some(Ok(Ok(Some(bytes)))) = waited else {
                if waited.is_none() {
                    hop_state.out.cancelled = true;
                } else if !matches!(waited, Some(Ok(Ok(None)))) {
                    hop_state.out.interrupted = true;
                }
                break;
            };
            hop_received = true;
            if let Ok(payloads) = hop_sse.push_bytes(&bytes) {
                for p in payloads {
                    hop_state.handle_payload(
                        ProviderDialect::GoogleGemini,
                        &p,
                        on_delta,
                        on_thinking,
                    );
                }
            } else {
                hop_state.out.interrupted = true;
                break;
            }
            if hop_state.terminal.is_hard() {
                break;
            }
        }
        for p in hop_sse.finish() {
            hop_state.handle_payload(ProviderDialect::GoogleGemini, &p, on_delta, on_thinking);
        }
        let hop_tail = hop_state.text_norm.finish();
        if !hop_tail.is_empty() {
            hop_state.out.full_text.push_str(&hop_tail);
            on_delta(&hop_tail);
        }
        hop_state.finalize(ProviderDialect::GoogleGemini);
        merge_hop_outcome(acc, hop_state.out);
    }
}

/// Resumes an interrupted server-side `background: true` SSE stream (`OpenAI` Responses
/// `starting_after` or Gemini Interactions `last_event_id`) up to [`MAX_BACKGROUND_RESUMES`].
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable parameters keep background resume streaming cancel-safe."
)]
pub(crate) async fn try_resume_background_stream<F, T>(
    client: &reqwest::Client,
    dialect: ProviderDialect,
    base: &str,
    auth: AuthMode,
    keys: &crate::credentials::KeyRing,
    cancel_flag: &std::sync::atomic::AtomicBool,
    state: &mut crate::wire_stream::StreamState,
    on_delta: &mut F,
    on_thinking: &mut T,
) where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    use std::sync::atomic::Ordering;
    for _ in 0..MAX_BACKGROUND_RESUMES {
        if !state.out.interrupted || state.out.cancelled || cancel_flag.load(Ordering::SeqCst) {
            break;
        }
        let Some(server_id) = state.out.provider_response_id.clone() else {
            break;
        };
        let Some(wire) = build_background_resume_request(
            dialect,
            base,
            auth,
            &server_id,
            state.out.last_event_id.as_deref(),
            state.out.last_sequence_number,
        ) else {
            break;
        };
        let mut notices = Vec::new();
        let disp = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => None,
            r = crate::providers::dispatch(client, wire, keys, &mut notices) => Some(r),
        };
        state.out.notices.extend(notices);
        let Some(Ok(mut resp)) = disp else {
            if cancel_flag.load(Ordering::SeqCst) {
                state.out.cancelled = true;
            }
            break;
        };
        state.out.interrupted = false;
        let mut sse = crate::sse::SseFramer::new();
        let mut received = false;
        loop {
            if cancel_flag.load(Ordering::SeqCst) {
                state.out.cancelled = true;
                break;
            }
            let idle = if received {
                crate::sse::STREAMING_LINE_TIMEOUT
            } else {
                crate::sse::INITIAL_LINE_TIMEOUT
            };
            let waited = tokio::select! {
                biased;
                () = crate::providers::until_cancelled(cancel_flag) => None,
                r = tokio::time::timeout(idle, resp.chunk()) => Some(r),
            };
            let Some(Ok(Ok(Some(bytes)))) = waited else {
                if waited.is_none() {
                    state.out.cancelled = true;
                } else if !matches!(waited, Some(Ok(Ok(None)))) {
                    state.out.interrupted = true;
                }
                break;
            };
            received = true;
            if let Ok(payloads) = sse.push_bytes(&bytes) {
                for p in payloads {
                    state.handle_payload(dialect, &p, on_delta, on_thinking);
                }
            } else {
                state.out.interrupted = true;
                break;
            }
            if state.terminal.is_hard() {
                break;
            }
        }
        for p in sse.finish() {
            state.handle_payload(dialect, &p, on_delta, on_thinking);
        }
        let tail = state.text_norm.finish();
        if !tail.is_empty() {
            state.out.full_text.push_str(&tail);
            on_delta(&tail);
        }
        state.finalize(dialect);
        if state.terminal.is_seen() {
            state.out.interrupted = false;
            break;
        }
        state.out.interrupted = true;
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;

    #[test]
    fn continuation_hop_preserves_baseline_and_attaches_token() {
        let baseline = WireRequest {
            dialect: ProviderDialect::GoogleGemini,
            method: reqwest::Method::POST,
            url: "https://generativelanguage.googleapis.com/v1beta/models/m:streamGenerateContent?alt=sse"
                .to_owned(),
            headers: HeaderMap::new(),
            body: Some(json!({
                "contents": [{"role": "user", "parts": [{"text": "prove it"}]}],
                "generationConfig": {"maxOutputTokens": 262_144},
            })),
            auth: AuthMode::Native,
            allow_insecure_http: false,
            fallback: None,
        };
        let hop = build_continuation_hop_request(&baseline, "tok_abc123", None, false);
        let body = hop.body.unwrap_or(Value::Null);
        assert_eq!(body.get("continuationToken"), Some(&json!("tok_abc123")));
        let count = body.get("contents").and_then(Value::as_array).map(Vec::len);
        assert_eq!(count, Some(1));
        assert_eq!(
            body.pointer("/generationConfig/maxOutputTokens"),
            Some(&json!(262_144))
        );
    }

    #[test]
    fn interactions_continuation_sets_previous_interaction_id_only_when_storing() {
        let baseline = WireRequest {
            dialect: ProviderDialect::GoogleGemini,
            method: reqwest::Method::POST,
            url: "https://generativelanguage.googleapis.com/v1beta/interactions".to_owned(),
            headers: HeaderMap::new(),
            body: Some(json!({
                "model": "m",
                "input": [{"role": "user", "content": [{"type": "text", "text": "go"}]}],
                "stream": true,
                "store": true,
            })),
            auth: AuthMode::Native,
            allow_insecure_http: false,
            fallback: None,
        };
        let hop_stored = build_continuation_hop_request(&baseline, "ct_1", Some("int_99"), true);
        let b1 = hop_stored.body.unwrap_or(Value::Null);
        assert_eq!(b1.get("continuation_token"), Some(&json!("ct_1")));
        assert_eq!(b1.get("previous_interaction_id"), Some(&json!("int_99")));

        let hop_private = build_continuation_hop_request(&baseline, "ct_1", Some("int_99"), false);
        let b2 = hop_private.body.unwrap_or(Value::Null);
        assert_eq!(b2.get("continuation_token"), Some(&json!("ct_1")));
        assert!(b2.get("previous_interaction_id").is_none());
    }

    #[test]
    fn background_resume_urls_follow_official_shapes() {
        let oai = build_background_resume_request(
            ProviderDialect::OpenAi,
            "https://api.openai.com/v1",
            AuthMode::Native,
            "resp_123",
            None,
            Some(42),
        );
        let want_oai = "https://api.openai.com/v1/responses/resp_123?stream=true&starting_after=42";
        assert_eq!(oai.map(|r| r.url).as_deref(), Some(want_oai));
        let gem = build_background_resume_request(
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
            AuthMode::Native,
            "int_456",
            Some("ev_77"),
            None,
        );
        let want_gem = "https://generativelanguage.googleapis.com/v1beta/interactions/int_456?stream=true&last_event_id=ev_77";
        assert_eq!(gem.map(|r| r.url).as_deref(), Some(want_gem));
    }
}
