//! Unit tests for `providers/client/`.
use super::*;
use bistre_protocol::{
    BistreError, BistreResult, DiagnosticKey, GenerationParams, NodeRecord, NodeRole,
    ProviderDialect, UsageMetrics,
};
use serde_json::{Value, json};
use std::collections::HashMap;
use std::time::Duration;

pub(crate) type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn terminal_events_per_dialect() {
    assert!(is_terminal_event(
        ProviderDialect::OpenAi,
        r#"{"type":"response.completed"}"#
    ));
    assert!(!is_terminal_event(
        ProviderDialect::OpenAi,
        r#"{"type":"response.output_text.delta","delta":"x"}"#
    ));
    assert!(is_terminal_event(
        ProviderDialect::Anthropic,
        r#"{"type":"message_stop"}"#
    ));
    assert!(is_terminal_event(
        ProviderDialect::GoogleGemini,
        r#"{"event_type":"interaction.completed","interaction":{"status":"completed"}}"#
    ));
    assert!(is_terminal_event(
        ProviderDialect::GoogleGemini,
        r#"{"candidates":[{"finishReason":"STOP"}]}"#
    ));
    assert!(!is_terminal_event(
        ProviderDialect::GoogleGemini,
        r#"{"event_type":"step.stop","index":0}"#
    ));
    assert!(is_terminal_event(
        ProviderDialect::CustomOpenAi,
        r#"{"choices":[{"delta":{},"finish_reason":"stop"}]}"#
    ));
    assert!(!is_terminal_event(
        ProviderDialect::CustomOpenAi,
        r#"{"choices":[{"delta":{"content":"x"},"finish_reason":null}]}"#
    ));
    assert!(is_terminal_event(ProviderDialect::CustomOpenAi, "[DONE]"));

    let mut usage = UsageMetrics::default();
    merge_sse_usage(
        ProviderDialect::GoogleGemini,
        r#"{"event_type":"interaction.completed","interaction":{"usage":{"total_input_tokens":12,"total_output_tokens":34,"total_cached_tokens":5}}}"#,
        &mut usage,
    );
    assert_eq!(
        (
            usage.input_tokens,
            usage.output_tokens,
            usage.cached_input_tokens
        ),
        (12, 34, 5)
    );
}

#[test]
fn get_sse_deltas_big_three_custom() {
    assert_eq!(
        extract_sse_delta(
            ProviderDialect::OpenAi,
            r#"{"type":"response.output_text.delta","delta":"hello "}"#
        )
        .as_deref(),
        Some("hello ")
    );
    assert_eq!(
        extract_sse_delta(
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"text":"gemini fallback"}]}}]}"#
        )
        .as_deref(),
        Some("gemini fallback")
    );
    assert_eq!(
        extract_sse_delta(
            ProviderDialect::Anthropic,
            r#"{"type":"content_block_delta","delta":{"type":"text_delta","text":"claude chunk"}}"#
        )
        .as_deref(),
        Some("claude chunk")
    );
    assert_eq!(
        extract_sse_delta(
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"delta":{"content":"custom chunk"}}]}"#
        )
        .as_deref(),
        Some("custom chunk")
    );
}

#[test]
fn merges_sse_usage_tokens_dialects() {
    let mut oa = UsageMetrics::default();
    merge_sse_usage(
        ProviderDialect::OpenAi,
        r#"{"type":"response.completed","response":{"usage":{"input_tokens":120,"output_tokens":45}}}"#,
        &mut oa,
    );
    assert_eq!((oa.input_tokens, oa.output_tokens), (120, 45));

    let mut ant = UsageMetrics::default();
    merge_sse_usage(
        ProviderDialect::Anthropic,
        r#"{"type":"message_start","message":{"usage":{"input_tokens":80}}}"#,
        &mut ant,
    );
    merge_sse_usage(
        ProviderDialect::Anthropic,
        r#"{"type":"message_delta","usage":{"output_tokens":32}}"#,
        &mut ant,
    );
    assert_eq!((ant.input_tokens, ant.output_tokens), (80, 32));

    let mut gem = UsageMetrics::default();
    merge_sse_usage(
        ProviderDialect::GoogleGemini,
        r#"{"usageMetadata":{"promptTokenCount":50,"candidatesTokenCount":25}}"#,
        &mut gem,
    );
    assert_eq!((gem.input_tokens, gem.output_tokens), (50, 25));
}

#[test]
fn get_thinking_deltas_dialects() {
    assert_eq!(
        extract_sse_thinking_delta(
            ProviderDialect::OpenAi,
            r#"{"type":"response.reasoning_summary_text.delta","delta":"step 1"}"#
        )
        .as_deref(),
        Some("step 1")
    );
    assert_eq!(
        extract_sse_thinking_delta(
            ProviderDialect::Anthropic,
            r#"{"type":"content_block_delta","delta":{"type":"thinking_delta","thinking":"pondering"}}"#
        )
        .as_deref(),
        Some("pondering")
    );
    assert_eq!(
        extract_sse_thinking_delta(
            ProviderDialect::GoogleGemini,
            r#"{"candidates":[{"content":{"parts":[{"thought":true,"text":"gem thought"}]}}]}"#
        )
        .as_deref(),
        Some("gem thought")
    );
    assert_eq!(
        extract_sse_thinking_delta(
            ProviderDialect::CustomOpenAi,
            r#"{"choices":[{"delta":{"reasoning_content":"deepseek chain"}}]}"#
        )
        .as_deref(),
        Some("deepseek chain")
    );
}

#[tokio::test]
async fn dispatch_fails_keys_heals_http() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider, user_turn};
    let server = MockServer::start(vec![
        Scripted::json(401, &json!({ "error": "bad key" })),
        Scripted::json(
            400,
            &json!({ "error": { "message": "Unknown parameter: stream_options" } }),
        ),
        Scripted::sse(
            "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n",
        ),
    ])
    .await?;
    let http = build_http_client()?;
    let profile = provider(
        ProviderDialect::CustomOpenAi,
        &format!("{}/v1", server.base()),
    );
    let ring = keys(&["key-a", "key-b"]);
    let cancel = AtomicStopSignal::new();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let outcome = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &ring,
            model: "m",
            system_prompt: "",
            history: &user_turn("hello"),
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await?;
    let seen = server.finish().await;
    assert_eq!(outcome.full_text, "hi");
    assert_eq!(
        outcome.applied_heals,
        [crate::error_policy::HealEvent::StripStreamOptions]
    );
    assert!(
        !outcome
            .notices
            .iter()
            .any(|(k, _)| *k == DiagnosticKey::ProviderRequestHealed)
    );
    let auth: Vec<_> = seen.iter().map(|r| r.header("authorization")).collect();
    let [first, second, third] = auth.as_slice() else {
        return Err(format!("expected 3 auth headers, got {}", auth.len()).into());
    };
    assert_ne!(first, second, "401 must fail over to the other key");
    assert_eq!(second, third, "HTTP 400 heal must stay on the working key");
    let mut used = [*first, *second];
    used.sort_unstable();
    assert_eq!(used, [Some("Bearer key-a"), Some("Bearer key-b")]);
    let [_, req1, req2] = seen.as_slice() else {
        return Err(format!("expected 3 requests, got {}", seen.len()).into());
    };
    assert!(req1.body_json()?.get("stream_options").is_some());
    assert!(req2.body_json()?.get("stream_options").is_none());
    Ok(())
}

#[tokio::test]
async fn a_strm_breaks_out_kept_not() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider, user_turn};
    // Promise far more bytes than are sent, then drop: the body read fails mid-stream.
    let server = MockServer::start(vec![
        Scripted::sse("data: {\"choices\":[{\"delta\":{\"content\":\"partial\"}}]}\n\n")
            .truncated(100_000),
    ])
    .await?;
    let http = build_http_client()?;
    let profile = provider(
        ProviderDialect::CustomOpenAi,
        &format!("{}/v1", server.base()),
    );
    let cancel = AtomicStopSignal::new();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let outcome = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["k"]),
            model: "m",
            system_prompt: "",
            history: &user_turn("hello"),
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await?;
    assert_eq!(server.finish().await.len(), 1, "never retried");
    assert_eq!(outcome.full_text, "partial");
    assert!(
        outcome.is_interrupted(),
        "a broken stream with output is an interrupted reply, not an error"
    );
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn stop_interrupts_req_waiting() -> TestResult {
    use std::sync::Arc;

    use crate::test_support::{MockServer, Scripted, keys, provider, user_turn};
    // Accepts and reads the request, then never answers (a provider stuck before headers).
    let server = MockServer::start(vec![Scripted::hang()]).await?;
    let http = build_http_client()?;
    let profile = provider(
        ProviderDialect::CustomOpenAi,
        &format!("{}/v1", server.base()),
    );
    let cancel = Arc::new(AtomicStopSignal::new());
    let stopper = Arc::clone(&cancel);
    crate::task_spawn::spawn_erased(async move {
        tokio::time::sleep(Duration::from_millis(150)).await;
        trigger_cancel(&stopper);
    });
    // Paused clock: elapsed is virtual time, so the bound is exact rather than load-dependent.
    let started = tokio::time::Instant::now();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let outcome = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["k"]),
            model: "m",
            system_prompt: "",
            history: &user_turn("hello"),
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await?;
    assert!(outcome.is_cancelled());
    // Stop at 150 ms plus at most one poll interval, far below the 300 s first-token budget.
    assert!(started.elapsed() <= Duration::from_millis(200));
    drop(server.finish().await);
    Ok(())
}

/// Opaque reasoning signatures replayed to another provider or wire format must be stripped
/// provider or step caused HTTP 400s. Bistre replays text only; this pins that down for every
/// dialect, including a reply produced by a different provider.
#[test]
fn replay_never_carries_think_sigs() {
    let secret_meta = serde_json::json!({
        "thinking_signature": "SIG-OPAQUE-123",
        "thought_signature": "SIG-OPAQUE-123",
        "reasoning_content": "hidden chain SIG-OPAQUE-123",
        "provider": "anthropic"
    })
    .to_string();
    let history = vec![
        NodeRecord {
            id: "u1".to_owned(),
            thread_id: "t".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "question".to_owned(),
            provider_meta_json: None,
            created_at_ms: 0,
        },
        NodeRecord {
            id: "a1".to_owned(),
            thread_id: "t".to_owned(),
            parent_id: Some("u1".to_owned()),
            role: NodeRole::Assistant,
            content: "answer".to_owned(),
            provider_meta_json: Some(secret_meta),
            created_at_ms: 1,
        },
        NodeRecord {
            id: "u2".to_owned(),
            thread_id: "t".to_owned(),
            parent_id: Some("a1".to_owned()),
            role: NodeRole::User,
            content: "follow-up".to_owned(),
            provider_meta_json: None,
            created_at_ms: 2,
        },
    ];
    for dialect in [
        ProviderDialect::OpenAi,
        ProviderDialect::GoogleGemini,
        ProviderDialect::Anthropic,
        ProviderDialect::CustomOpenAi,
    ] {
        let params = GenerationParams::default();
        let wire = build_stream_request(
            dialect,
            "https://example.invalid/v1",
            "m",
            "",
            &history,
            params.clone(),
            false,
        );
        let mut bodies = vec![wire.body_value().to_string()];
        if let Some(fallback) = build_stream_fallback_request(
            dialect,
            "https://example.invalid/v1",
            "m",
            "",
            &history,
            &params,
            false,
        ) {
            bodies.push(fallback.body_value().to_string());
        }
        for body in bodies {
            assert!(
                body.contains("answer"),
                "{dialect:?} must replay the reply text"
            );
            assert!(
                !body.contains("SIG-OPAQUE-123"),
                "{dialect:?} leaked provider metadata"
            );
        }
    }
}

#[test]
fn gemini_generate_content_thoughts() {
    let thought_chunk = r#"{"candidates":[{"content":{"parts":[{"thought":true,"text":"secret chain"},{"text":"visible answer"}]}}]}"#;
    assert_eq!(
        extract_sse_thinking_delta(ProviderDialect::GoogleGemini, thought_chunk).as_deref(),
        Some("secret chain")
    );
    assert_eq!(
        extract_sse_delta(ProviderDialect::GoogleGemini, thought_chunk).as_deref(),
        Some("visible answer")
    );

    // Non-streaming plain-JSON fallbacks across OpenAI Responses, Anthropic, and CustomOpenAi.
    let oai_plain = r#"{"id":"resp_1","output":[{"type":"message","content":[{"type":"output_text","text":"Hi OAI"}]}]}"#;
    assert_eq!(
        extract_sse_delta(ProviderDialect::OpenAi, oai_plain).as_deref(),
        Some("Hi OAI")
    );
    let anth_plain = r#"{"type":"message","content":[{"type":"text","text":"Hi Claude"}]}"#;
    assert_eq!(
        extract_sse_delta(ProviderDialect::Anthropic, anth_plain).as_deref(),
        Some("Hi Claude")
    );
    let custom_plain = r#"{"choices":[{"message":{"content":"Hi Local"}}]}"#;
    assert_eq!(
        extract_sse_delta(ProviderDialect::CustomOpenAi, custom_plain).as_deref(),
        Some("Hi Local")
    );
}

/// A provider that redirects to another host never receives a second, keyed request
/// there. reqwest strips `Authorization` across hosts but not `x-api-key` / `x-goog-api-key`,
/// and a 307 re-sends the body, so the provider client follows no redirects at all.
#[tokio::test]
async fn a_cross_host_redir_never_fwd_key() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider, user_turn};
    let elsewhere = MockServer::start(vec![Scripted::sse(
        "event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n",
    )])
    .await?;
    let other_port = elsewhere
        .base()
        .rsplit(':')
        .next()
        .unwrap_or_default()
        .to_owned();
    let origin = MockServer::start(vec![Scripted::status(307).with_header(
        "Location",
        &format!("http://localhost:{other_port}/v1/messages"),
    )])
    .await?;
    let http = build_http_client()?;
    let profile = provider(ProviderDialect::Anthropic, &format!("{}/v1", origin.base()));
    let cancel = AtomicStopSignal::new();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let outcome = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["sk-ant-secret"]),
            model: "m",
            system_prompt: "",
            history: &user_turn("private prompt"),
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await;
    assert!(outcome.is_err(), "a redirect is an error, not a reply");
    assert_eq!(origin.finish().await.len(), 1);
    let forwarded = elsewhere.finish().await;
    assert!(
        forwarded.is_empty(),
        "redirect target received {} request(s), key header: {:?}",
        forwarded.len(),
        forwarded.first().and_then(|r| r.header("x-api-key"))
    );
    Ok(())
}

/// When the stream buffer cap trips after text was already shown, the reply keeps that
/// text and is marked interrupted. It is never retried (that would show and bill it twice).
#[tokio::test]
async fn buf_cap_out_marks_reply_cut() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider, user_turn};
    let mut body = String::from("data: {\"choices\":[{\"delta\":{\"content\":\"hi\"}}]}\n\ndata: ");
    body.push_str(&"a".repeat(crate::sse::MAX_SSE_BUFFER_BYTES + 1024));
    let server = MockServer::start(vec![Scripted::sse(body)]).await?;
    let http = build_http_client()?;
    let profile = provider(
        ProviderDialect::CustomOpenAi,
        &format!("{}/v1", server.base()),
    );
    let cancel = AtomicStopSignal::new();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let outcome = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["k"]),
            model: "m",
            system_prompt: "",
            history: &user_turn("hello"),
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await;
    drop(server.finish().await);
    let outcome = outcome?;
    assert_eq!(outcome.full_text, "hi");
    assert!(outcome.is_interrupted(), "kept and marked interrupted");
    Ok(())
}

/// A provider file uploaded for one request under `store: false` is deleted even when
/// the stream then fails, not only on success.
#[tokio::test]
async fn an_temp_upload_del_stream_fails() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys, provider, user_turn};
    let dir = tempfile::tempdir()?;
    let bytes = vec![7_u8; crate::attachments::MAX_INLINE_BYTES + 1];
    let hash = blake3::hash(&bytes).to_hex().to_string();
    std::fs::create_dir_all(dir.path().join("attachments"))?;
    bistre_protocol::atomic_write_bytes(
        &dir.path().join("attachments").join(format!("{hash}.bin")),
        &bytes,
    )?;
    let meta = json!({ "attachments": [{
        "id": "att_1",
        "name": "big.bin",
        "mime_type": "application/octet-stream",
        "blob_rel_path": format!("attachments/{hash}.bin"),
        "size_bytes": bytes.len(),
        "blake3_hex": hash,
    }]});
    let mut history = user_turn("look");
    for node in &mut history {
        if node.role == NodeRole::User {
            node.provider_meta_json = Some(meta.to_string());
        }
    }
    let server = MockServer::start(vec![
        Scripted::json(200, &json!({ "id": "file_1" })),
        Scripted::sse("").truncated(4096),
        Scripted::json(200, &json!({ "deleted": true })),
    ])
    .await?;
    let http = build_http_client()?;
    let profile = provider(ProviderDialect::OpenAi, &format!("{}/v1", server.base()));
    let cancel = AtomicStopSignal::new();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let outcome = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["k"]),
            model: "m",
            system_prompt: "",
            history: &history,
            gen_params: GenerationParams::default(),
            data_dir: Some(dir.path()),
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await;
    let seen = server.finish().await;
    assert!(outcome.is_err(), "nothing arrived: the stream failed");
    let calls: Vec<(String, String)> = seen
        .iter()
        .map(|r| (r.method.clone(), r.path.clone()))
        .collect();
    assert!(
        calls.contains(&("DELETE".to_owned(), "/v1/files/file_1".to_owned())),
        "{calls:?}"
    );
    Ok(())
}

/// A Gemini base URL that already ends in `/v1beta` (the old preset) never produces
/// `/v1beta/v1beta/...`; every dialect's endpoint comes from one descriptor.
#[test]
fn gemini_base_ver_never_doubles() {
    use std::collections::HashMap;
    let history = crate::test_support::user_turn("hi");
    let opts = StreamRequestOptions::default();
    for base in [
        "https://generativelanguage.googleapis.com",
        "https://generativelanguage.googleapis.com/",
        "https://generativelanguage.googleapis.com/v1beta",
        "https://generativelanguage.googleapis.com/v1beta/",
    ] {
        let empty = HashMap::<String, String>::new();
        let params = GenerationParams::default();
        let wire = build_stream_request_full(
            ProviderDialect::GoogleGemini,
            base,
            "gemini-x",
            "",
            &history,
            params.clone(),
            false,
            None,
            &empty,
            &opts,
        );
        assert_eq!(
            wire.url, "https://generativelanguage.googleapis.com/v1beta/interactions",
            "{base}"
        );
        let fallback = build_stream_fb_request_full(&StreamFallbackInput {
            dialect: ProviderDialect::GoogleGemini,
            base,
            model: "gemini-x",
            system_prompt: "",
            history: &history,
            gen_params: &params,
            data_dir: None,
            gemini_uris: &empty,
            options: &opts,
        })
        .map_or_else(String::new, |f| f.url);
        assert_eq!(
            fallback,
            "https://generativelanguage.googleapis.com/v1beta/models/gemini-x:streamGenerateContent?alt=sse",
            "{base}"
        );
    }
    assert_eq!(
        ProviderDialect::GoogleGemini.default_endpoint_path(),
        "/v1beta/interactions"
    );
    assert_eq!(
        ProviderDialect::OpenAi.default_endpoint_path(),
        "/responses"
    );
    assert_eq!(
        crate::credentials::resolve_base_url(ProviderDialect::Anthropic, " "),
        ProviderDialect::Anthropic.default_base_url()
    );
}

/// The URLs shown for a provider are the ones it is called at.
#[test]
fn resolved_eps_match_urls_called() {
    use crate::credentials::resolve_endpoint;
    let gemini = resolve_endpoint(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com/v1beta/",
    );
    assert_eq!(
        gemini.chat_url,
        "https://generativelanguage.googleapis.com/v1beta/interactions"
    );
    assert_eq!(
        gemini.models_url,
        "https://generativelanguage.googleapis.com/v1beta/models"
    );
    let custom = resolve_endpoint(ProviderDialect::CustomOpenAi, "");
    assert_eq!(
        custom.chat_url,
        "http://127.0.0.1:11434/v1/chat/completions"
    );
    assert_eq!(custom.models_url, "http://127.0.0.1:11434/v1/models");
}

async fn stream_once(
    script: Vec<crate::test_support::Scripted>,
) -> Result<(BistreResult<StreamOutcome>, usize), Box<dyn std::error::Error>> {
    crate::test_support::stream_once_with_delta(script, |_| {}).await
}

/// An HTTP 200 whose body is a plain JSON error fails at once with the provider's
/// reason; it is never classified as a dropped stream and retried for minutes.
#[tokio::test]
async fn a_plain_json_err_body_fails() -> TestResult {
    use crate::test_support::Scripted;
    let (res, requests) = stream_once(vec![Scripted::json(
        200,
        &json!({ "error": { "message": "model 'm' not found", "code": "model_not_found" } }),
    )])
    .await?;
    let err = res.err().ok_or("must fail")?;
    assert_eq!(err.key, DiagnosticKey::ProviderRequestFailed);
    let detail = err.detail_code.unwrap_or_default();
    assert!(detail.contains("stream_error:model_not_found"), "{detail}");
    assert!(detail.contains("reason=model 'm' not found"), "{detail}");
    assert!(!crate::turn_context::is_auto_retryable(
        &BistreError::with_detail(DiagnosticKey::ProviderRequestFailed, detail)
    ));
    assert_eq!(requests, 1);
    Ok(())
}

/// A reply cut by the output limit says so (it is not a silent "complete").
#[tokio::test]
async fn a_reply_cut_out_limit_reports() -> TestResult {
    use crate::test_support::Scripted;
    let (res, _) = stream_once(vec![Scripted::sse(
        "data: {\"choices\":[{\"delta\":{\"content\":\"half\"},\"finish_reason\":\"length\"}]}\n\ndata: [DONE]\n\n",
    )])
    .await?;
    let out = res?;
    assert_eq!(out.full_text, "half");
    assert_eq!(out.finish, Some(crate::finish::FinishKind::Length));
    Ok(())
}

/// An HTTP error keeps the provider's own reason in the diagnostic detail.
#[tokio::test]
async fn an_http_error_keeps_provs_reason() -> TestResult {
    use crate::test_support::Scripted;
    let (res, _) = stream_once(vec![Scripted::json(
        404,
        &json!({ "error": { "message": "The model `m` does not exist" } }),
    )])
    .await?;
    let detail = res.err().and_then(|e| e.detail_code).unwrap_or_default();
    assert!(
        detail.contains("reason=The model `m` does not exist"),
        "{detail}"
    );
    Ok(())
}

fn at<'a>(v: &'a Value, ptr: &str) -> &'a Value {
    v.pointer(ptr).unwrap_or(&Value::Null)
}

fn test_node(id: &str, role: NodeRole, content: &str, meta: Option<String>) -> NodeRecord {
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t".to_owned(),
        parent_id: None,
        role,
        content: content.to_owned(),
        provider_meta_json: meta,
        created_at_ms: 1,
    }
}

/// Newer models append top-level
/// `instructions` after `input`, so the system prompt goes first in `input` as a `developer`
/// message, keeping the cached prefix stable. Replayed `function_call` items carry the
/// documented `status: "completed"` they had when the API returned them.
#[test]
fn openai_resps_put_sys_prm_first() {
    let call_meta = json!({ "tool_calls": [
        { "call_id": "c1", "name": "read", "arguments_json": "{}" }
    ]})
    .to_string();
    let result_meta = json!({ "tool_result": { "call_id": "c1", "name": "read" } }).to_string();
    let history = vec![
        test_node("u", NodeRole::User, "hi", None),
        test_node("a", NodeRole::Assistant, "", Some(call_meta)),
        test_node("r", NodeRole::Tool, "ok", Some(result_meta)),
    ];
    let wire = build_stream_request(
        ProviderDialect::OpenAi,
        "https://example.invalid/v1",
        "m",
        "Be brief.",
        &history,
        GenerationParams::default(),
        false,
    );
    let body = wire.body_value();
    assert!(body.get("instructions").is_none(), "{body}");
    assert_eq!(at(&body, "/input/0/role"), "developer");
    assert_eq!(at(&body, "/input/0/content"), "Be brief.");
    let call = at(&body, "/input")
        .as_array()
        .and_then(|items| items.iter().find(|i| at(i, "/type") == "function_call"))
        .cloned()
        .unwrap_or_default();
    assert_eq!(at(&call, "/status"), "completed", "{body}");
}

fn chained_openai_wire(system_prompt: &str, history: &[NodeRecord], first_new: usize) -> Value {
    let opts = StreamRequestOptions {
        previous_server_id: Some("resp_1"),
        chain_first_new_index: first_new,
        private_requests: false,
        ..StreamRequestOptions::default()
    };
    build_stream_request_full(
        ProviderDialect::OpenAi,
        "https://example.invalid/v1",
        "m",
        system_prompt,
        history,
        GenerationParams::default(),
        true,
        None,
        &HashMap::<String, String>::new(),
        &opts,
    )
    .body_value()
}

/// A chained `OpenAI` request does not resend the system prompt (it stays in the stored
/// conversation, per the prompt-caching guide) and carries `previous_response_id`.
#[test]
fn a_chained_openai_req_not_resend() {
    let history = vec![test_node("u", NodeRole::User, "two", None)];
    let body = chained_openai_wire("Be brief.", &history, 0);
    assert_eq!(at(&body, "/previous_response_id"), "resp_1");
    assert_eq!(at(&body, "/input").as_array().map(Vec::len), Some(1));
    assert_eq!(at(&body, "/input/0/role"), "user");
}

/// Chaining right after a tool call still sends the tool's result (its call is in the
/// stored reply, before the chain point).
#[test]
fn a_chained_req_tool_call_sends() {
    let call_meta = json!({ "tool_calls": [
        { "call_id": "c1", "name": "read", "arguments_json": "{}" }
    ]})
    .to_string();
    let result_meta = json!({ "tool_result": { "call_id": "c1", "name": "read" } }).to_string();
    let history = vec![
        test_node("u", NodeRole::User, "hi", None),
        test_node("a", NodeRole::Assistant, "", Some(call_meta)),
        test_node("r", NodeRole::Tool, "ok", Some(result_meta)),
    ];
    let body = chained_openai_wire("", &history, 2);
    assert_eq!(at(&body, "/input").as_array().map(Vec::len), Some(1));
    assert_eq!(at(&body, "/input/0/type"), "function_call_output");
    assert_eq!(at(&body, "/input/0/call_id"), "c1");
}

/// A wrong URL (404) is never retried: it fails at once.
#[tokio::test]
async fn a_not_found_ep_never_retried() -> TestResult {
    use crate::test_support::Scripted;
    let (res, requests) = stream_once(vec![Scripted::json(404, &json!({}))]).await?;
    let err = res.err().ok_or("must fail")?;
    assert!(!crate::turn_context::is_auto_retryable(&err), "{err:?}");
    assert_eq!(requests, 1);
    Ok(())
}

/// A stream that went silent while the app was in the background ends when the app comes
/// back (kept as an interrupted reply), instead of waiting out the 90 s idle timeout.
#[tokio::test]
async fn a_strm_stalled_resume_ends_app() -> TestResult {
    use crate::test_support::Scripted;
    let script = vec![
        Scripted::sse("data: {\"choices\":[{\"delta\":{\"content\":\"half\"}}]}\n\n").then_hang(),
    ];
    let mut resumed = false;
    let (res, _) = tokio::time::timeout(
        Duration::from_secs(10),
        crate::test_support::stream_once_with_delta(script, |d| {
            if !resumed && d.contains("half") {
                resumed = true;
                note_app_resumed();
            }
        }),
    )
    .await
    .map_err(|_| "stalled stream still waiting after resume")??;
    let out = res?;
    assert!(resumed && out.full_text == "half" && out.is_interrupted());
    Ok(())
}

/// Advanced > Endpoint path replaces the request path, and Advanced > Authentication picks
/// how the key travels: a Bearer header for any dialect, or a `key` query parameter added
/// to the sent URL only.
#[tokio::test]
async fn the_advanced_ep_path_auth_used() -> TestResult {
    use crate::test_support::{MockServer, Scripted, keys};
    let reply = "data: {\"choices\":[{\"delta\":{\"content\":\"hi\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    let server = MockServer::start(vec![Scripted::sse(reply), Scripted::sse(reply)]).await?;
    let http = build_http_client()?;
    let base = format!("{}/v1", server.base());
    let request = |auth| {
        let opts = StreamRequestOptions {
            endpoint_path: Some("/gateway/chat"),
            auth_mode: auth,
            ..StreamRequestOptions::default()
        };
        build_stream_request_full(
            ProviderDialect::Anthropic,
            &base,
            "m",
            "",
            &crate::test_support::user_turn("hello"),
            GenerationParams::default(),
            false,
            None,
            &HashMap::<String, String>::new(),
            &opts,
        )
    };
    let ring = keys(&["k1"]);
    let mut notices = Vec::new();
    let bearer = request(AuthMode::Bearer);
    dispatch(&http, bearer, &ring, &mut notices).await?;
    let query = request(AuthMode::Query);
    assert!(!query.url.contains("k1"), "the stored URL holds no key");
    dispatch(&http, query, &ring, &mut notices).await?;
    let seen = server.finish().await;
    let (r0, r1) = (seen.first().ok_or("req 0")?, seen.get(1).ok_or("req 1")?);
    assert_eq!(r0.path, "/v1/gateway/chat");
    assert_eq!(r0.header("authorization"), Some("Bearer k1"));
    assert_eq!(r0.header("x-api-key"), None);
    assert_eq!(r1.path, "/v1/gateway/chat?key=k1");
    assert_eq!(r1.header("authorization"), None);
    assert_eq!(r1.header("x-api-key"), None);
    Ok(())
}

async fn stream_dialect_bg(
    dialect: ProviderDialect,
    base_suffix: &str,
    script: Vec<crate::test_support::Scripted>,
) -> Result<(BistreResult<StreamOutcome>, usize), Box<dyn std::error::Error>> {
    use crate::test_support::{MockServer, keys, provider, user_turn};
    let server = MockServer::start(script).await?;
    let http = build_http_client()?;
    let profile = provider(dialect, &format!("{}{base_suffix}", server.base()));
    let cancel = AtomicStopSignal::new();
    let opts = StreamRequestOptions {
        store: true,
        background_long_decode: true,
        ..StreamRequestOptions::default()
    };
    let res = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["k"]),
            model: crate::test_support::TEST_CHAT_MODEL,
            system_prompt: "",
            history: &user_turn("hello"),
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await;
    Ok((res, server.finish().await.len()))
}

#[tokio::test]
async fn openai_progress_early_eof_ret() -> TestResult {
    use crate::test_support::Scripted;
    let frame = "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_early_eof\",\"status\":\"in_progress\"}}\n\n";
    let (res, requests) =
        stream_dialect_bg(ProviderDialect::OpenAi, "/v1", vec![Scripted::sse(frame)]).await?;
    let err = res.err().ok_or("expected retryable eof_before_output")?;
    assert_eq!(err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(err.detail_code.as_deref(), Some("eof_before_output"));
    assert!(crate::turn_context::is_auto_retryable(&err));
    assert_eq!(requests, 1);
    Ok(())
}

#[tokio::test]
async fn gemini_progress_eof_strm_io() -> TestResult {
    use crate::test_support::Scripted;
    let eof_frame = "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_early_eof\",\"status\":\"in_progress\"}}\n\n";
    let (eof_res, eof_count) = stream_dialect_bg(
        ProviderDialect::GoogleGemini,
        "",
        vec![Scripted::sse(eof_frame)],
    )
    .await?;
    let eof_err = eof_res.err().ok_or("expected eof_before_output")?;
    assert_eq!(eof_err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(eof_err.detail_code.as_deref(), Some("eof_before_output"));
    assert!(crate::turn_context::is_auto_retryable(&eof_err));
    assert_eq!(eof_count, 1);

    let io_frame = "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_io_drop\",\"status\":\"in_progress\"}}\n\n";
    let (io_res, io_count) = stream_dialect_bg(
        ProviderDialect::GoogleGemini,
        "",
        vec![Scripted::sse(io_frame).truncated(4096)],
    )
    .await?;
    let io_err = io_res.err().ok_or("expected stream_io error")?;
    assert_eq!(io_err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(io_err.detail_code.as_deref(), Some("stream_io"));
    assert!(crate::turn_context::is_auto_retryable(&io_err));
    assert_eq!(io_count, 1);
    Ok(())
}

#[tokio::test]
async fn partial_out_disconnect_marks_cut() -> TestResult {
    use crate::test_support::Scripted;
    let text_body = concat!(
        "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_text\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"partial\"}\n\n",
    );
    let (text_res, _) = stream_dialect_bg(
        ProviderDialect::OpenAi,
        "/v1",
        vec![Scripted::sse(text_body)],
    )
    .await?;
    let text_out = text_res?;
    assert!(text_out.is_interrupted());
    assert_eq!(text_out.full_text, "partial");
    assert_eq!(text_out.provider_response_id.as_deref(), Some("resp_text"));

    let think_body = concat!(
        "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_think\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"event_type\":\"content.delta\",\"delta\":{\"type\":\"thought\",\"thought\":\"hmm\"}}\n\n",
    );
    let (think_res, _) = stream_dialect_bg(
        ProviderDialect::GoogleGemini,
        "",
        vec![Scripted::sse(think_body).truncated(4096)],
    )
    .await?;
    let think_out = think_res?;
    assert!(think_out.is_interrupted());
    assert_eq!(think_out.thinking_text, "hmm");
    assert_eq!(think_out.provider_response_id.as_deref(), Some("int_think"));

    let tool_body = concat!(
        "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_tool\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\"}}\n\n",
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"call_id\":\"c1\",\"name\":\"read\",\"arguments\":\"{}\"}}\n\n",
    );
    let (tool_res, _) = stream_dialect_bg(
        ProviderDialect::OpenAi,
        "/v1",
        vec![Scripted::sse(tool_body).truncated(4096)],
    )
    .await?;
    let tool_out = tool_res?;
    assert!(tool_out.is_interrupted());
    assert_eq!(tool_out.tool_calls.len(), 1);
    assert_eq!(tool_out.provider_response_id.as_deref(), Some("resp_tool"));
    Ok(())
}

async fn spawn_delayed_http_server(
    header_delay: Duration,
    first_chunk: &'static str,
    chunk_delay: Duration,
    second_chunk: &'static str,
) -> Result<(String, tokio::task::JoinHandle<()>), Box<dyn std::error::Error>> {
    spawn_delayed_http_server_gated(header_delay, first_chunk, None, chunk_delay, second_chunk)
        .await
}

async fn spawn_delayed_http_server_gated(
    header_delay: Duration,
    first_chunk: &'static str,
    before_chunk_delay: Option<tokio::sync::oneshot::Receiver<()>>,
    chunk_delay: Duration,
    second_chunk: &'static str,
) -> Result<(String, tokio::task::JoinHandle<()>), Box<dyn std::error::Error>> {
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = crate::task_spawn::spawn_erased(async move {
        let Ok((mut sock, _)) = listener.accept().await else {
            return;
        };
        let mut raw = Vec::new();
        let mut req_buf = [0_u8; 4096];
        let mut head_end = None;
        while head_end.is_none() {
            let Ok(n) = sock.read(&mut req_buf).await else {
                break;
            };
            if n == 0 {
                break;
            }
            raw.extend_from_slice(req_buf.get(..n).unwrap_or(&[]));
            head_end = raw.windows(4).position(|w| w == b"\r\n\r\n").map(|p| p + 4);
        }
        if let Some(end) = head_end {
            let content_len = String::from_utf8_lossy(raw.get(..end).unwrap_or(&[]))
                .lines()
                .skip(1)
                .find_map(|line| {
                    let (k, v) = line.split_once(':')?;
                    k.trim()
                        .eq_ignore_ascii_case("content-length")
                        .then(|| match v.trim().parse::<usize>() {
                            Ok(n) => Some(n),
                            Err(_) => None,
                        })
                        .flatten()
                })
                .unwrap_or(0);
            while raw.len() < end + content_len {
                let Ok(n) = sock.read(&mut req_buf).await else {
                    break;
                };
                if n == 0 {
                    break;
                }
                raw.extend_from_slice(req_buf.get(..n).unwrap_or(&[]));
            }
        }
        if !header_delay.is_zero() {
            tokio::time::sleep(header_delay).await;
        }
        if first_chunk.is_empty() && second_chunk.is_empty() {
            return;
        }
        let header = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n";
        if sock.write_all(header.as_bytes()).await.is_err() {
            return;
        }
        if !first_chunk.is_empty() {
            let chunk = format!("{:x}\r\n{first_chunk}\r\n", first_chunk.len());
            if sock.write_all(chunk.as_bytes()).await.is_err() {
                return;
            }
            let _flush = sock.flush().await;
        }
        let mut paused_here = false;
        if let Some(gate) = before_chunk_delay {
            let _received = gate.await;
            tokio::task::yield_now().await;
            tokio::time::pause();
            paused_here = true;
        }
        if !chunk_delay.is_zero() {
            tokio::time::sleep(chunk_delay).await;
        }
        if paused_here {
            tokio::time::resume();
        }
        if !second_chunk.is_empty() {
            let chunk = format!("{:x}\r\n{second_chunk}\r\n", second_chunk.len());
            if sock.write_all(chunk.as_bytes()).await.is_err() {
                return;
            }
        }
        let _end = sock.write_all(b"0\r\n\r\n").await;
        let _flush = sock.flush().await;
    });
    Ok((format!("http://{addr}"), handle))
}

#[tokio::test(start_paused = true)]
async fn high_effort_stream_survives_300s() -> TestResult {
    use crate::test_support::{keys, provider, user_turn};
    let body = concat!(
        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"deep\"}\n\n",
        "data: {\"type\":\"response.completed\",\"response\":{\"status\":\"completed\"}}\n\n",
    );
    let (base, srv) =
        spawn_delayed_http_server(Duration::from_secs(350), body, Duration::ZERO, "").await?;
    let profile = provider(ProviderDialect::OpenAi, &format!("{base}/v1"));
    let http = bistre_platform::http_clients::provider_client()?;
    let params = GenerationParams {
        reasoning_effort: bistre_protocol::ReasoningEffort::High,
        ..GenerationParams::default()
    };
    let history = user_turn("think");
    let cancel = AtomicStopSignal::new();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let out = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["k"]),
            model: "test-reasoning-model",
            system_prompt: "",
            history: &history,
            gen_params: params.clone(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await?;
    srv.abort();
    assert_eq!(out.full_text, "deep");
    assert!(!out.is_interrupted());

    let (stall_base, stall_srv) =
        spawn_delayed_http_server(Duration::from_secs(650), "", Duration::ZERO, "").await?;
    let stall_profile = provider(ProviderDialect::OpenAi, &format!("{stall_base}/v1"));
    let start = tokio::time::Instant::now();
    let err = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &stall_profile,
            keys: &keys(&["k"]),
            model: "test-reasoning-model",
            system_prompt: "",
            history: &history,
            gen_params: params,
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await
    .err()
    .ok_or("expected idle_timeout at 600s")?;
    stall_srv.abort();
    assert_eq!(err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(err.detail_code.as_deref(), Some("idle_timeout"));
    assert!(start.elapsed() >= Duration::from_secs(600));
    Ok(())
}

async fn assert_server_tool_stall_timeout(
    dialect: ProviderDialect,
    path_suffix: &str,
    first_chunk: &'static str,
) -> TestResult {
    use crate::test_support::{keys, provider, user_turn};
    let (base, srv) =
        spawn_delayed_http_server(Duration::ZERO, first_chunk, Duration::from_secs(650), "")
            .await?;
    let profile = provider(dialect, &format!("{base}{path_suffix}"));
    let http = bistre_platform::http_clients::provider_client()?;
    let history = user_turn("search");
    let cancel = AtomicStopSignal::new();
    let start = tokio::time::Instant::now();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let out = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["k"]),
            model: "test-chat-model",
            system_prompt: "",
            history: &history,
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |_| {},
        |_| {},
    )
    .await?;
    srv.abort();
    assert!(out.is_interrupted());
    assert!(start.elapsed() >= Duration::from_secs(600));
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn openai_srv_tool_stall_times_out() -> TestResult {
    let first = "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"web_search_call\",\"id\":\"ws_1\",\"status\":\"in_progress\"}}\n\n";
    assert_server_tool_stall_timeout(ProviderDialect::OpenAi, "/v1", first).await
}

#[tokio::test(start_paused = true)]
async fn gemini_srv_tool_stall_times_out() -> TestResult {
    let first = "data: {\"event_type\":\"step.start\",\"step\":{\"type\":\"google_search_call\",\"id\":\"gs_1\"}}\n\n";
    assert_server_tool_stall_timeout(ProviderDialect::GoogleGemini, "", first).await
}

#[tokio::test]
async fn anthropic_srv_tool_live_post() -> TestResult {
    use crate::test_support::{keys, provider, user_turn};
    let first = concat!(
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"checking \"}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_1\",\"name\":\"web_search\"}}\n\n",
        "data: {\"type\":\"content_block_delta\",\"index\":1,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\":\\\"rust\\\"}\"}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
    );
    let second = concat!(
        "data: {\"type\":\"content_block_start\",\"index\":2,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srv_1\",\"content\":[]}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":2}\n\n",
        "data: {\"type\":\"content_block_start\",\"index\":3,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n",
        "data: {\"type\":\"content_block_delta\",\"index\":3,\"delta\":{\"type\":\"text_delta\",\"text\":\"found\"}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":3}\n\n",
        "data: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"}}\n\n",
        "data: {\"type\":\"message_stop\"}\n\n",
    );
    let (first_tx, first_rx) = tokio::sync::oneshot::channel();
    let mut first_tx = Some(first_tx);
    let (base, srv) = spawn_delayed_http_server_gated(
        Duration::ZERO,
        first,
        Some(first_rx),
        Duration::from_secs(200),
        second,
    )
    .await?;
    let profile = provider(ProviderDialect::Anthropic, &format!("{base}/v1"));
    let http = bistre_platform::http_clients::provider_client()?;
    let history = user_turn("search");
    let cancel = AtomicStopSignal::new();
    let opts = StreamRequestOptions {
        private_requests: true,
        ..StreamRequestOptions::default()
    };
    let out = stream_completion(
        StreamCompletionRequest {
            client: &http,
            provider: &profile,
            keys: &keys(&["k"]),
            model: "test-chat-model",
            system_prompt: "",
            history: &history,
            gen_params: GenerationParams::default(),
            data_dir: None,
            options: &opts,
            cancel_flag: &cancel,
        },
        |delta| {
            if !delta.is_empty()
                && let Some(tx) = first_tx.take()
            {
                let _sent = tx.send(());
            }
        },
        |_| {},
    )
    .await?;
    srv.abort();
    assert_eq!(out.full_text, "checking found");
    assert!(!out.is_interrupted());
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn anthropic_srv_tool_stall_times() -> TestResult {
    let first = concat!(
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_1\",\"name\":\"web_search\"}}\n\n",
        "data: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"input_json_delta\",\"partial_json\":\"{\\\"query\\\":\\\"rust\\\"}\"}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
    );
    assert_server_tool_stall_timeout(ProviderDialect::Anthropic, "/v1", first).await
}

#[tokio::test(start_paused = true)]
async fn fetch_mdls_bounds_stalled() -> TestResult {
    use crate::test_support::{keys, provider};
    let (base, srv) =
        spawn_delayed_http_server(Duration::from_secs(120), "", Duration::ZERO, "").await?;
    let profile = provider(ProviderDialect::OpenAi, &format!("{base}/v1"));
    let http = bistre_platform::http_clients::provider_client()?;
    let start = tokio::time::Instant::now();
    let err = fetch_models_with_auth(&http, &profile, &keys(&["k"]), AuthMode::Native, false)
        .await
        .err()
        .ok_or("expected control-plane timeout")?;
    srv.abort();
    assert_eq!(err.key, DiagnosticKey::ProviderRequestFailed);
    assert!(start.elapsed() < Duration::from_secs(60));
    Ok(())
}

#[tokio::test]
async fn openai_hosted_tools_drop_marks() -> TestResult {
    use crate::test_support::Scripted;
    let search_eof = concat!(
        "data: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_ws\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"web_search_call\",\"id\":\"ws_1\",\"status\":\"in_progress\"}}\n\n",
    );
    let (res, requests) = stream_dialect_bg(
        ProviderDialect::OpenAi,
        "/v1",
        vec![Scripted::sse(search_eof)],
    )
    .await?;
    let out = res?;
    assert!(out.is_interrupted());
    assert_eq!(requests, 1);

    let code_io = concat!(
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"code_interpreter_call\",\"id\":\"ci_1\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"code_interpreter_call\",\"id\":\"ci_1\",\"status\":\"completed\"}}\n\n",
    );
    let (res, requests) = stream_dialect_bg(
        ProviderDialect::OpenAi,
        "/v1",
        vec![Scripted::sse(code_io).truncated(4096)],
    )
    .await?;
    let out = res?;
    assert!(out.is_interrupted());
    assert_eq!(requests, 1);

    let mcp_err = concat!(
        "data: {\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"mcp_call\",\"id\":\"mcp_1\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"mcp_call\",\"id\":\"mcp_1\",\"status\":\"completed\"}}\n\n",
        "data: {\"type\":\"error\",\"error\":{\"code\":\"server_error\",\"message\":\"upstream reset\"}}\n\n",
    );
    let (res, requests) =
        stream_dialect_bg(ProviderDialect::OpenAi, "/v1", vec![Scripted::sse(mcp_err)]).await?;
    let out = res?;
    assert!(out.is_interrupted());
    assert_eq!(requests, 1);
    Ok(())
}

#[tokio::test]
async fn anthropic_gemini_hosted_tools() -> TestResult {
    use crate::test_support::Scripted;
    let anth_eof = concat!(
        "data: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_ws\",\"usage\":{\"input_tokens\":10,\"output_tokens\":1}}}\n\n",
        "data: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"server_tool_use\",\"id\":\"srv_1\",\"name\":\"web_search\"}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":0}\n\n",
        "data: {\"type\":\"content_block_start\",\"index\":1,\"content_block\":{\"type\":\"web_search_tool_result\",\"tool_use_id\":\"srv_1\",\"content\":[]}}\n\n",
        "data: {\"type\":\"content_block_stop\",\"index\":1}\n\n",
    );
    let (res, requests) = stream_dialect_bg(
        ProviderDialect::Anthropic,
        "/v1",
        vec![Scripted::sse(anth_eof)],
    )
    .await?;
    assert!(res?.is_interrupted());
    assert_eq!(requests, 1);

    let gem_io = concat!(
        "data: {\"event_type\":\"interaction.created\",\"interaction\":{\"id\":\"int_code\",\"status\":\"in_progress\"}}\n\n",
        "data: {\"event_type\":\"step.start\",\"step\":{\"type\":\"code_execution_call\",\"id\":\"ce_1\"}}\n\n",
        "data: {\"event_type\":\"step.start\",\"step\":{\"type\":\"code_execution_result\",\"call_id\":\"ce_1\"}}\n\n",
    );
    let (res, requests) = stream_dialect_bg(
        ProviderDialect::GoogleGemini,
        "",
        vec![Scripted::sse(gem_io).truncated(4096)],
    )
    .await?;
    assert!(res?.is_interrupted());
    assert_eq!(requests, 1);
    Ok(())
}
