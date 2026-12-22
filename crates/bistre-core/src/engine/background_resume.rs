//! Server-side `background: true` SSE stream resumption (`OpenAI` Responses `starting_after`,
//! Gemini Interactions `last_event_id`), snapshot fallback on expired replay cursors, and
//! explicit server-side job cancellation.

use std::sync::atomic::{AtomicBool, Ordering};
use std::time::Duration;

use bistre_protocol::{ProviderDialect, ReasoningEffort};
use reqwest::header::{ACCEPT, HeaderMap, HeaderValue};
use serde_json::Value;

use crate::finish::FinishKind;
use crate::providers::{AuthMode, WireRequest};
use crate::wire_stream::StreamState;

/// Maximum bounded GET SSE reconnect attempts for a dropped `background: true` stream.
const MAX_BACKGROUND_RESUMES: usize = 2;

/// Bounded timeout for explicit server-side background job cancellation requests.
const BACKGROUND_CANCEL_TIMEOUT: Duration = Duration::from_secs(5);

/// Immutable transport parameters for background SSE resumption and cancellation.
pub(crate) struct BackgroundResumeCtx<'a> {
    pub client: &'a reqwest::Client,
    pub dialect: ProviderDialect,
    pub base: &'a str,
    pub auth: AuthMode,
    pub keys: &'a crate::credentials::KeyRing,
    pub effort: &'a ReasoningEffort,
    pub allow_insecure_http: bool,
    pub include_gemini_api_revision: bool,
    pub cancel_flag: &'a AtomicBool,
}

fn background_headers(
    dialect: ProviderDialect,
    accept: &'static str,
    include_gemini_api_revision: bool,
) -> HeaderMap {
    let mut headers = HeaderMap::new();
    headers.insert(ACCEPT, HeaderValue::from_static(accept));
    if dialect == ProviderDialect::GoogleGemini
        && include_gemini_api_revision
        && let Some(rev) = crate::request_body::resolved_gemini_api_revision()
    {
        headers.insert("Api-Revision", HeaderValue::from_static(rev));
    }
    headers
}

fn background_resource_url(
    dialect: ProviderDialect,
    base: &str,
    server_id: &str,
) -> Option<String> {
    let root = dialect.api_root(base).trim_end_matches('/');
    match dialect {
        ProviderDialect::OpenAi => Some(format!("{root}/responses/{server_id}")),
        ProviderDialect::GoogleGemini => Some(format!("{root}/v1beta/interactions/{server_id}")),
        ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => None,
    }
}

/// Builds a GET SSE resume request for a server-side `background: true` response/interaction,
/// URL-encoding cursor parameters and preserving the Gemini `Api-Revision` header.
#[expect(
    clippy::too_many_arguments,
    reason = "Explicit immutable transport fields for stateless URL construction."
)]
#[must_use]
pub(crate) fn build_background_resume_request(
    dialect: ProviderDialect,
    base: &str,
    auth: AuthMode,
    server_id: &str,
    last_event_id: Option<&str>,
    last_seq: Option<u64>,
    allow_insecure_http: bool,
    include_gemini_api_revision: bool,
) -> Option<WireRequest> {
    let resource = background_resource_url(dialect, base, server_id)?;
    let Ok(mut parsed) = reqwest::Url::parse(&resource) else {
        return None;
    };
    {
        let mut qp = parsed.query_pairs_mut();
        qp.append_pair("stream", "true");
        match dialect {
            ProviderDialect::OpenAi => {
                if let Some(seq) = last_seq {
                    qp.append_pair("starting_after", &seq.to_string());
                }
            }
            ProviderDialect::GoogleGemini => {
                if let Some(ev) = last_event_id.filter(|s| !s.is_empty()) {
                    qp.append_pair("last_event_id", ev);
                }
            }
            ProviderDialect::Anthropic | ProviderDialect::CustomOpenAi => {}
        }
    }
    Some(WireRequest {
        dialect,
        method: reqwest::Method::GET,
        url: parsed.into(),
        headers: background_headers(dialect, "text/event-stream", include_gemini_api_revision),
        body: None,
        auth,
        allow_insecure_http,
        fallback: None,
    })
}

/// Builds a non-streaming GET snapshot request (`GET /responses/{id}` / `GET /interactions/{id}`)
/// used when the SSE replay cursor expires (HTTP 404/410).
#[must_use]
pub(crate) fn build_background_snapshot_request(
    dialect: ProviderDialect,
    base: &str,
    auth: AuthMode,
    server_id: &str,
    allow_insecure_http: bool,
    include_gemini_api_revision: bool,
) -> Option<WireRequest> {
    let url = background_resource_url(dialect, base, server_id)?;
    Some(WireRequest {
        dialect,
        method: reqwest::Method::GET,
        url,
        headers: background_headers(dialect, "application/json", include_gemini_api_revision),
        body: None,
        auth,
        allow_insecure_http,
        fallback: None,
    })
}

/// Builds an explicit server-side cancel request (`POST .../cancel`) so orphaned `background: true`
/// jobs do not continue accruing cost after local cancellation or tier fallback.
#[must_use]
pub(crate) fn build_background_cancel_request(
    dialect: ProviderDialect,
    base: &str,
    auth: AuthMode,
    server_id: &str,
    allow_insecure_http: bool,
    include_gemini_api_revision: bool,
) -> Option<WireRequest> {
    let resource = background_resource_url(dialect, base, server_id)?;
    Some(WireRequest {
        dialect,
        method: reqwest::Method::POST,
        url: format!("{resource}/cancel"),
        headers: background_headers(dialect, "application/json", include_gemini_api_revision),
        body: None,
        auth,
        allow_insecure_http,
        fallback: None,
    })
}

/// Issues a best-effort bounded server-side cancel for a `background: true` job.
pub(crate) async fn cancel_background_server_job(ctx: &BackgroundResumeCtx<'_>, server_id: &str) {
    let Some(wire) = build_background_cancel_request(
        ctx.dialect,
        ctx.base,
        ctx.auth,
        server_id,
        ctx.allow_insecure_http,
        ctx.include_gemini_api_revision,
    ) else {
        return;
    };
    let mut notices = Vec::new();
    match tokio::time::timeout(
        BACKGROUND_CANCEL_TIMEOUT,
        crate::providers::dispatch(ctx.client, wire, ctx.keys, &mut notices),
    )
    .await
    {
        Ok(Ok(_)) => {}
        Ok(Err(err)) => {
            tracing::warn!(
                key = err.key.as_key(),
                detail = err.detail_code.as_deref().unwrap_or_default(),
                "background server job cancel failed"
            );
        }
        Err(_) => {
            tracing::warn!("background server job cancel timed out");
        }
    }
}

fn apply_snapshot_body<F, T>(
    dialect: ProviderDialect,
    body_text: &str,
    state: &mut StreamState,
    on_delta: &mut F,
    on_thinking: &mut T,
) where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    let Ok(val) = serde_json::from_str::<Value>(body_text) else {
        return;
    };
    let status = val
        .get("status")
        .or_else(|| val.pointer("/interaction/status"))
        .and_then(Value::as_str)
        .unwrap_or("");
    if status.eq_ignore_ascii_case("in_progress") || status.eq_ignore_ascii_case("queued") {
        state.out.background_in_progress = true;
        state.out.interrupted = true;
        return;
    }
    state.out.background_in_progress = false;
    let mut snap = StreamState::default();
    snap.allowed_tool_names
        .clone_from(&state.allowed_tool_names);
    snap.handle_payload(dialect, body_text, &mut |_| {}, &mut |_| {});
    let snap_tail = snap.text_norm.finish();
    if !snap_tail.is_empty() {
        snap.out.full_text.push_str(&snap_tail);
    }
    snap.finalize(dialect);
    merge_snapshot_diff(state, snap, on_delta, on_thinking);
}

fn reasoning_block_matches(
    existing: &crate::replay_policy::ReasoningBlock,
    incoming: &crate::replay_policy::ReasoningBlock,
) -> bool {
    use crate::replay_policy::ReasoningBlock;
    if existing == incoming {
        return true;
    }
    match (existing, incoming) {
        (
            ReasoningBlock::OpenAiReasoning {
                id: a_id,
                encrypted_content: a_enc,
                ..
            },
            ReasoningBlock::OpenAiReasoning {
                id: b_id,
                encrypted_content: b_enc,
                ..
            },
        ) => (!a_id.is_empty() && a_id == b_id) || (!a_enc.is_empty() && a_enc == b_enc),
        (
            ReasoningBlock::AnthropicThinking {
                signature: a_sig, ..
            },
            ReasoningBlock::AnthropicThinking {
                signature: b_sig, ..
            },
        ) => !a_sig.is_empty() && a_sig == b_sig,
        _ => false,
    }
}

fn merge_snapshot_diff<F, T>(
    state: &mut StreamState,
    snap: StreamState,
    on_delta: &mut F,
    on_thinking: &mut T,
) where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    if let Some(suffix) = snap.out.full_text.strip_prefix(&state.out.full_text) {
        if !suffix.is_empty() {
            state.out.full_text.push_str(suffix);
            on_delta(suffix);
        }
    } else if state.out.full_text.is_empty() && !snap.out.full_text.is_empty() {
        on_delta(&snap.out.full_text);
        state.out.full_text = snap.out.full_text;
    }
    if let Some(suffix) = snap
        .out
        .thinking_text
        .strip_prefix(&state.out.thinking_text)
    {
        if !suffix.is_empty() {
            state.out.thinking_text.push_str(suffix);
            on_thinking(suffix);
        }
    } else if state.out.thinking_text.is_empty() && !snap.out.thinking_text.is_empty() {
        on_thinking(&snap.out.thinking_text);
        state.out.thinking_text = snap.out.thinking_text;
    }
    for block in snap.out.reasoning_blocks {
        if !state
            .out
            .reasoning_blocks
            .iter()
            .any(|existing| reasoning_block_matches(existing, &block))
        {
            state.out.reasoning_blocks.push(block);
        }
    }
    for call in snap.out.tool_calls {
        if !state
            .out
            .tool_calls
            .iter()
            .any(|c| c.call_id == call.call_id)
        {
            state.out.tool_calls.push(call);
        }
    }
    if !snap.out.usage.is_zero() {
        state.out.usage = snap.out.usage;
    }
    if snap.out.finish.is_some() {
        state.out.finish = snap.out.finish;
    }
    if snap.out.continuation_token.is_some() {
        state.out.continuation_token = snap.out.continuation_token;
    }
    if snap.terminal.is_seen() || state.out.finish.is_some() {
        state.terminal.mark_hard();
    }
    state.out.interrupted =
        matches!(state.out.finish, Some(FinishKind::Error { .. })) || !state.terminal.is_seen();
}

async fn try_fetch_background_snapshot<F, T>(
    ctx: &BackgroundResumeCtx<'_>,
    server_id: &str,
    state: &mut StreamState,
    on_delta: &mut F,
    on_thinking: &mut T,
) where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    let Some(wire) = build_background_snapshot_request(
        ctx.dialect,
        ctx.base,
        ctx.auth,
        server_id,
        ctx.allow_insecure_http,
        ctx.include_gemini_api_revision,
    ) else {
        return;
    };
    let mut notices = Vec::new();
    let disp = tokio::select! {
        biased;
        () = crate::providers::until_cancelled(ctx.cancel_flag) => None,
        r = crate::providers::dispatch(ctx.client, wire, ctx.keys, &mut notices) => Some(r),
    };
    state.out.notices.extend(notices);
    match disp {
        None => state.out.cancelled = true,
        Some(Ok(resp)) => {
            if let Ok(body_text) = resp.text().await {
                apply_snapshot_body(ctx.dialect, &body_text, state, on_delta, on_thinking);
            }
        }
        Some(Err(err)) => {
            if err
                .detail_code
                .as_deref()
                .is_some_and(|d| d.starts_with("http_404") || d.starts_with("http_410"))
            {
                state.out.provider_response_id = None;
                state.out.background_in_progress = false;
            }
        }
    }
}

/// Resumes an interrupted server-side `background: true` SSE stream (`OpenAI` Responses
/// `starting_after` or Gemini Interactions `last_event_id`) up to [`MAX_BACKGROUND_RESUMES`].
pub(crate) async fn try_resume_background_stream<F, T>(
    ctx: &BackgroundResumeCtx<'_>,
    state: &mut StreamState,
    on_delta: &mut F,
    on_thinking: &mut T,
) where
    F: FnMut(&str) + Send,
    T: FnMut(&str) + Send,
{
    state.is_resumed_stream = true;
    for _ in 0..MAX_BACKGROUND_RESUMES {
        if !state.out.interrupted || state.out.cancelled || ctx.cancel_flag.load(Ordering::SeqCst) {
            break;
        }
        let Some(server_id) = state.out.provider_response_id.clone() else {
            break;
        };
        let Some(wire) = build_background_resume_request(
            ctx.dialect,
            ctx.base,
            ctx.auth,
            &server_id,
            state.out.last_event_id.as_deref(),
            state.out.last_sequence_number,
            ctx.allow_insecure_http,
            ctx.include_gemini_api_revision,
        ) else {
            break;
        };
        let mut notices = Vec::new();
        let disp = tokio::select! {
            biased;
            () = crate::providers::until_cancelled(ctx.cancel_flag) => None,
            r = crate::providers::dispatch(ctx.client, wire, ctx.keys, &mut notices) => Some(r),
        };
        state.out.notices.extend(notices);
        let resp = match disp {
            None => {
                state.out.cancelled = true;
                break;
            }
            Some(Ok(resp)) => resp,
            Some(Err(err)) => {
                if err
                    .detail_code
                    .as_deref()
                    .is_some_and(|d| d.starts_with("http_404") || d.starts_with("http_410"))
                {
                    try_fetch_background_snapshot(ctx, &server_id, state, on_delta, on_thinking)
                        .await;
                }
                break;
            }
        };
        state.out.interrupted = false;
        crate::long_decode::drain_sse_stream_with_idle_tracker(
            resp,
            ctx.dialect,
            ctx.effort,
            ctx.cancel_flag,
            state,
            on_delta,
            on_thinking,
        )
        .await;
        if (!state.out.cancelled && !state.terminal.is_seen())
            || matches!(state.out.finish, Some(FinishKind::Error { .. }))
            || state.out.background_in_progress
        {
            state.out.interrupted = true;
        } else {
            state.out.interrupted = false;
            break;
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn background_resume_urls_encode_cursor_and_preserve_api_revision() {
        let oai = build_background_resume_request(
            ProviderDialect::OpenAi,
            "https://api.openai.com/v1",
            AuthMode::Native,
            "resp_123",
            None,
            Some(42),
            false,
            false,
        );
        let want_oai = "https://api.openai.com/v1/responses/resp_123?stream=true&starting_after=42";
        assert_eq!(oai.map(|r| r.url).as_deref(), Some(want_oai));
        let gem = build_background_resume_request(
            ProviderDialect::GoogleGemini,
            "https://generativelanguage.googleapis.com",
            AuthMode::Native,
            "int_456",
            Some("ev_77+a/b"),
            None,
            false,
            true,
        );
        assert!(gem.is_some());
        if let Some(gem) = gem {
            assert_eq!(
                gem.url,
                "https://generativelanguage.googleapis.com/v1beta/interactions/int_456?stream=true&last_event_id=ev_77%2Ba%2Fb"
            );
            let rev = gem
                .headers
                .get("Api-Revision")
                .and_then(|v| match v.to_str() {
                    Ok(s) => Some(s),
                    Err(_) => None,
                });
            assert_eq!(rev, crate::request_body::resolved_gemini_api_revision());
        }
    }

    #[test]
    fn merge_snapshot_diff_retains_and_deduplicates_reasoning_blocks() {
        use crate::replay_policy::ReasoningBlock;
        let b1 = ReasoningBlock::OpenAiReasoning {
            id: "rs_1".to_owned(),
            summary: vec![],
            encrypted_content: "enc_1".to_owned(),
        };
        let b2 = ReasoningBlock::OpenAiReasoning {
            id: "rs_2".to_owned(),
            summary: vec![],
            encrypted_content: "enc_2".to_owned(),
        };
        let mut state = StreamState::default();
        state.out.reasoning_blocks.push(b1.clone());
        let mut snap = StreamState::default();
        snap.out.reasoning_blocks = vec![b1.clone(), b2.clone()];
        merge_snapshot_diff(&mut state, snap, &mut |_| {}, &mut |_| {});
        assert_eq!(state.out.reasoning_blocks, vec![b1, b2]);
    }
}
