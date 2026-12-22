//! Long-decode continuation (Gemini client-side loop) and shared SSE drain helper.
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

use std::collections::HashSet;
use std::sync::atomic::{AtomicBool, Ordering};

use bistre_protocol::{BistreResult, ProviderDialect, ReasoningEffort};
use serde_json::Value;

use crate::finish::FinishKind;
use crate::providers::WireRequest;
use crate::providers::idle_timeout::StreamIdleTracker;
use crate::wire_stream::{StreamOutcome, StreamState};

/// Hard upper bound on sequential Gemini client-side continuation hops for one reply.
pub(crate) const MAX_CONTINUATION_HOPS: usize = 16;

/// Extracts declared tool names from dialect-formatted `tools_wire` definitions.
#[must_use]
pub(crate) fn extract_allowed_tool_names(tools_wire: Option<&[Value]>) -> Option<HashSet<String>> {
    let tools = tools_wire?;
    let mut names = HashSet::new();
    for t in tools {
        if let Some(n) = t
            .get("name")
            .or_else(|| t.pointer("/function/name"))
            .and_then(Value::as_str)
            .filter(|s| !s.is_empty())
        {
            names.insert(n.to_owned());
        }
        if let Some(decls) = t.get("functionDeclarations").and_then(Value::as_array) {
            for d in decls {
                if let Some(n) = d
                    .get("name")
                    .and_then(Value::as_str)
                    .filter(|s| !s.is_empty())
                {
                    names.insert(n.to_owned());
                }
            }
        }
    }
    (!names.is_empty()).then_some(names)
}

/// Immutable transport parameters for Gemini client-side continuation hops.
pub(crate) struct GeminiHopCtx<'a> {
    pub client: &'a reqwest::Client,
    pub baseline_wire: &'a WireRequest,
    pub keys: &'a crate::credentials::KeyRing,
    pub store_server_state: bool,
    pub effort: &'a ReasoningEffort,
    pub allowed_tool_names: Option<&'a HashSet<String>>,
    pub cancel_flag: &'a AtomicBool,
}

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
        if obj.contains_key("input") {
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
    if hop.last_event_id.is_some() {
        acc.last_event_id = hop.last_event_id;
    }
    if hop.last_sequence_number.is_some() {
        acc.last_sequence_number = hop.last_sequence_number;
    }
    acc.cancelled |= hop.cancelled;
    acc.interrupted = hop.interrupted;
    acc.finish = hop.finish;
    acc.error_reason = hop.error_reason;
    acc.notices.extend(hop.notices);
    acc.grounding.extend(hop.grounding);
    acc.media.extend(hop.media);
    crate::continuation::merge_usage_totals(&mut acc.usage, &hop.usage);
    acc.elapsed_ms = acc.elapsed_ms.saturating_add(hop.elapsed_ms);
    acc.decode_ms = acc.decode_ms.saturating_add(hop.decode_ms);
    acc.visible_decode_ms = acc.visible_decode_ms.saturating_add(hop.visible_decode_ms);
    acc.output_chunks = acc.output_chunks.saturating_add(hop.output_chunks);
    acc.visible_chunks = acc.visible_chunks.saturating_add(hop.visible_chunks);
    acc.continuation_token = hop.continuation_token;
    acc.dropped_incomplete_tool_calls |= hop.dropped_incomplete_tool_calls;
    acc.dispatched |= hop.dispatched;
    acc.background_in_progress = hop.background_in_progress;
}

/// Drains one SSE response stream using the monotonic 3-state [`StreamIdleTracker`].
pub(crate) async fn drain_sse_stream_with_idle_tracker<F, T>(
    mut resp: reqwest::Response,
    dialect: ProviderDialect,
    effort: &ReasoningEffort,
    cancel_flag: &AtomicBool,
    state: &mut StreamState,
    on_delta: &mut F,
    on_thinking: &mut T,
) where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    let mut sse = crate::sse::SseFramer::new();
    let mut idle = StreamIdleTracker::for_effort(effort, tokio::time::Instant::now());
    loop {
        if cancel_flag.load(Ordering::SeqCst) {
            state.out.cancelled = true;
            break;
        }
        let waited = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(cancel_flag) => None,
            r = async {
                if idle.is_paused() {
                    Ok(resp.chunk().await)
                } else {
                    tokio::time::timeout_at(idle.deadline(), resp.chunk()).await
                }
            } => Some(r),
        };
        let Some(Ok(Ok(Some(bytes)))) = waited else {
            if waited.is_none() {
                state.out.cancelled = true;
            } else if !matches!(waited, Some(Ok(Ok(None)))) {
                state.out.interrupted = true;
            }
            break;
        };
        let Ok(frames) = sse.push_frames(&bytes) else {
            state.out.interrupted = true;
            break;
        };
        for f in frames {
            let before = state.semantic_delta_count;
            state.handle_frame(dialect, &f, on_delta, on_thinking);
            let now = tokio::time::Instant::now();
            if state.semantic_delta_count > before
                && let Some(phase) = state.last_semantic_phase
            {
                idle.on_semantic_phase(phase, now);
            }
            idle.sync_server_tool_pause(state.server_tool_active, now);
        }
        if state.terminal.is_hard() {
            break;
        }
    }
    for f in sse.finish_frames() {
        state.handle_frame(dialect, &f, on_delta, on_thinking);
    }
    let tail = state.text_norm.finish();
    if !tail.is_empty() {
        state.out.full_text.push_str(&tail);
        on_delta(&tail);
    }
}

/// Runs sequential Gemini client-side continuation hops while the provider returns
/// `FinishKind::Continuation` with an opaque `continuation_token` (up to [`MAX_CONTINUATION_HOPS`]),
/// invoking `before_hop` for Wallet Shield budget re-checks before each hop.
pub(crate) async fn run_gemini_continuation_hops<F, T, H, Fut>(
    ctx: &GeminiHopCtx<'_>,
    before_hop: &mut H,
    acc: &mut StreamOutcome,
    on_delta: &mut F,
    on_thinking: &mut T,
) where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
    H: FnMut(bistre_protocol::UsageMetrics) -> Fut,
    Fut: Future<Output = BistreResult<()>> + Send,
{
    let mut hops = 0_usize;
    while !acc.cancelled
        && !acc.interrupted
        && acc.finish == Some(FinishKind::Continuation)
        && hops < MAX_CONTINUATION_HOPS
        && let Some(token) = acc.continuation_token.take()
    {
        if let Err(err) = before_hop(acc.usage).await {
            acc.notices
                .push((err.key, err.detail_code.unwrap_or_default()));
            acc.interrupted = true;
            break;
        }
        hops += 1;
        let hop_wire = build_continuation_hop_request(
            ctx.baseline_wire,
            &token,
            acc.provider_response_id.as_deref(),
            ctx.store_server_state,
        );
        let mut hop_state = StreamState::default();
        hop_state.started_at = Some(std::time::Instant::now());
        hop_state.allowed_tool_names = ctx.allowed_tool_names.cloned();
        let hop_disp = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(ctx.cancel_flag) => None,
            r = crate::providers::dispatch(ctx.client, hop_wire, ctx.keys, &mut hop_state.out.notices) => Some(r),
        };
        let Some(Ok(hop_resp)) = hop_disp else {
            acc.interrupted = !ctx.cancel_flag.load(Ordering::SeqCst);
            acc.cancelled = ctx.cancel_flag.load(Ordering::SeqCst);
            break;
        };
        hop_state.out.dispatched = true;
        drain_sse_stream_with_idle_tracker(
            hop_resp,
            ProviderDialect::GoogleGemini,
            ctx.effort,
            ctx.cancel_flag,
            &mut hop_state,
            on_delta,
            on_thinking,
        )
        .await;
        hop_state.finalize(ProviderDialect::GoogleGemini);
        if (!hop_state.out.cancelled && !hop_state.terminal.is_seen())
            || matches!(hop_state.out.finish, Some(FinishKind::Error { .. }))
        {
            hop_state.out.interrupted = true;
        }
        merge_hop_outcome(acc, hop_state.out);
    }
}

/// Evaluates stream-end error/EOF state, runs Tier-0 background SSE resumption (and server-side
/// cancellation on user cancel), and drives Gemini client-side continuation hops.
#[expect(
    clippy::too_many_arguments,
    reason = "Coordinates post-stream error classification, Tier-0 resume, and Gemini hops."
)]
pub(crate) async fn finish_stream_with_resumes_and_hops<F, T, H, Fut>(
    bg_ctx: &crate::engine::background_resume::BackgroundResumeCtx<'_>,
    gem_ctx: &GeminiHopCtx<'_>,
    can_bg_resume: bool,
    disable_continuation: bool,
    state: &mut StreamState,
    on_delta: &mut F,
    on_thinking: &mut T,
    before_gemini_hop: &mut H,
) -> BistreResult<()>
where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
    H: FnMut(bistre_protocol::UsageMetrics) -> Fut,
    Fut: Future<Output = BistreResult<()>> + Send,
{
    if let Some(FinishKind::Error { retryable, code }) = state.out.finish.clone()
        && !state.out.cancelled
    {
        let no_output = state.out.full_text.is_empty()
            && state.out.thinking_text.is_empty()
            && state.out.tool_calls.is_empty();
        if no_output {
            let mut detail = format!("stream_error:{}", crate::finish::sanitize_reason(&code));
            if let Some(reason) = state.out.error_reason.as_deref() {
                detail.push_str(";reason=");
                detail.push_str(reason);
            }
            let key = if retryable {
                bistre_protocol::DiagnosticKey::ProviderStreamInterrupted
            } else {
                bistre_protocol::DiagnosticKey::ProviderRequestFailed
            };
            return Err(bistre_protocol::BistreError::with_detail(key, detail));
        }
        state.out.interrupted = true;
    }
    if !state.out.cancelled && !state.terminal.is_seen() {
        state.out.interrupted = true;
    }
    if state.out.interrupted && !state.out.cancelled && can_bg_resume {
        crate::engine::background_resume::try_resume_background_stream(
            bg_ctx,
            state,
            on_delta,
            on_thinking,
        )
        .await;
    }
    // R2-E6: finalize once after all background SSE resumes conclude so partial tool slots,
    // grounding, and media accumulated before disconnect are preserved across resumes.
    state.finalize(bg_ctx.dialect);
    if state.out.cancelled
        && can_bg_resume
        && !state.terminal.is_seen()
        && let Some(server_id) = state.out.provider_response_id.as_deref()
    {
        crate::engine::background_resume::cancel_background_server_job(bg_ctx, server_id).await;
    }
    if !state.out.cancelled
        && !state.terminal.is_seen()
        && !state.out.background_in_progress
        && state.out.full_text.is_empty()
        && state.out.thinking_text.is_empty()
        && state.out.tool_calls.is_empty()
    {
        return Err(bistre_protocol::BistreError::with_detail(
            bistre_protocol::DiagnosticKey::ProviderStreamInterrupted,
            "eof_before_output",
        ));
    }
    if bg_ctx.dialect == ProviderDialect::GoogleGemini && !disable_continuation {
        run_gemini_continuation_hops(
            gem_ctx,
            before_gemini_hop,
            &mut state.out,
            on_delta,
            on_thinking,
        )
        .await;
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::providers::AuthMode;
    use reqwest::header::HeaderMap;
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
}
