//! Structural regression guards for the modular provider client and dead hop-guard removal.

use std::fs;
use std::path::{Path, PathBuf};

fn collect_rs_files(dir: &Path, out: &mut Vec<PathBuf>) -> std::io::Result<()> {
    for entry in fs::read_dir(dir)? {
        let entry = entry?;
        let path = entry.path();
        let file_type = entry.file_type()?;
        if file_type.is_dir() {
            collect_rs_files(&path, out)?;
        } else if path.extension().and_then(|e| e.to_str()) == Some("rs") {
            out.push(path);
        }
    }
    Ok(())
}

#[test]
fn provider_client_has_no_too_many_lines_or_arguments_suppressions() -> std::io::Result<()> {
    let client_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src/providers/client");
    let mut files = Vec::new();
    collect_rs_files(&client_dir, &mut files)?;
    assert!(
        !files.is_empty(),
        "expected modular client files under {}",
        client_dir.display()
    );

    let forbidden = [
        concat!("too_many_", "lines"),
        concat!("too_many_", "arguments"),
    ];
    let mut hits = Vec::new();
    for file in files {
        if file.file_name().and_then(|n| n.to_str()) == Some("guard_tests.rs") {
            continue;
        }
        let content = bistre_protocol::read_bounded_to_string(&file, 16 * 1024 * 1024)?;
        for token in forbidden {
            if content.contains(token) {
                hits.push(format!("{}: {token}", file.display()));
            }
        }
    }
    assert!(
        hits.is_empty(),
        "unexpected lint suppression in providers/client: {hits:?}"
    );
    Ok(())
}

#[test]
fn dead_gemini_hop_guard_plumbing_is_absent_from_core() -> std::io::Result<()> {
    let src_dir = Path::new(env!("CARGO_MANIFEST_DIR")).join("src");
    let mut files = Vec::new();
    collect_rs_files(&src_dir, &mut files)?;
    assert!(!files.is_empty(), "expected rust sources under src/");

    let forbidden = [
        concat!("stream_completion_", "with_hop_guard"),
        concat!("HopGuard", "Fn"),
        concat!("reserve_gemini_", "hop_budget"),
        concat!("extra_", "reservations"),
    ];
    let mut hits = Vec::new();
    for file in files {
        if file.file_name().and_then(|n| n.to_str()) == Some("guard_tests.rs") {
            continue;
        }
        let content = bistre_protocol::read_bounded_to_string(&file, 16 * 1024 * 1024)?;
        for token in forbidden {
            if content.contains(token) {
                hits.push(format!("{}: {token}", file.display()));
            }
        }
    }
    assert!(
        hits.is_empty(),
        "dead hop-guard plumbing references found: {hits:?}"
    );
    Ok(())
}

#[test]
fn current_thread_stream_wire_prep_offloads_attachment_io() -> Result<(), Box<dyn std::error::Error>>
{
    use std::collections::HashMap;

    use bistre_protocol::{GenerationParams, NodeRecord, NodeRole, ProviderDialect};
    use serde_json::json;

    use super::lifecycle::AtomicStopSignal;
    use super::stream::{PreparedStream, StreamCompletionRequest};
    use super::wire_prep::{build_and_record_wire, prepare_attachment_metadata};
    use crate::attachment_upload::UploadedAttachmentRefs;
    use crate::off_worker::test_util::{
        assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
    };
    use crate::privacy_policy::StreamRequestOptions;

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let stored = crate::attachments::store_attachment_bytes(
            dir.path(),
            "notes.txt".to_owned(),
            "text/plain".to_owned(),
            b"offloaded stream attachment payload",
        )?;
        let node = NodeRecord {
            id: "n_wire_offload".to_owned(),
            thread_id: "t_wire_offload".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "Summarize the file".to_owned(),
            provider_meta_json: Some(json!({ "attachments": [stored] }).to_string()),
            created_at_ms: 0,
        };
        let history = vec![node];
        let provider =
            crate::test_support::provider(ProviderDialect::OpenAi, "https://api.openai.com/v1");
        let keys = crate::test_support::keys(&["sk-test"]);
        let client = crate::providers::build_http_client()?;
        let options = StreamRequestOptions::default();
        let cancel_flag = AtomicStopSignal::new();
        let req = StreamCompletionRequest {
            client: &client,
            provider: &provider,
            keys: &keys,
            model: "test-chat-model",
            system_prompt: "You are helpful.",
            history: &history,
            gen_params: GenerationParams::default(),
            data_dir: Some(dir.path()),
            options: &options,
            cancel_flag: &cancel_flag,
        };

        let (unsent, extracted_files) =
            assert_future_runs_on_blocking_pool(prepare_attachment_metadata(
                req.data_dir,
                req.history,
                &HashMap::new(),
                req.provider.dialect,
                false,
                None,
            ))
            .await??;
        let prepared = PreparedStream {
            clean_model: "test-chat-model",
            base: "https://api.openai.com/v1",
            primary_key: "sk-test",
            store_server_state: false,
            uploaded: UploadedAttachmentRefs::default(),
            extracted_files,
        };
        let wire =
            assert_future_runs_on_blocking_pool(build_and_record_wire(&req, &prepared, &options))
                .await??;

        assert!(unsent.is_empty(), "text attachment should be sendable");
        assert!(
            prepared
                .extracted_files
                .get("notes.txt")
                .is_some_and(|s| s.contains("offloaded stream attachment payload"))
        );
        let expected_b64 = base64::Engine::encode(
            &base64::engine::general_purpose::STANDARD,
            b"offloaded stream attachment payload",
        );
        assert!(wire.body_value().to_string().contains(&expected_b64));
        Ok(())
    })
}

#[cfg(test)]
fn attachment_history(
    dir: &Path,
    name: &str,
    mime_type: &str,
    payload: &[u8],
) -> Result<Vec<bistre_protocol::NodeRecord>, Box<dyn std::error::Error>> {
    use bistre_protocol::{NodeRecord, NodeRole};
    use serde_json::json;

    let stored = crate::attachments::store_attachment_bytes(
        dir,
        name.to_owned(),
        mime_type.to_owned(),
        payload,
    )?;
    Ok(vec![NodeRecord {
        id: format!("n_{name}"),
        thread_id: format!("t_{name}"),
        parent_id: None,
        role: NodeRole::User,
        content: "Summarize".to_owned(),
        provider_meta_json: Some(json!({ "attachments": [stored] }).to_string()),
        created_at_ms: 0,
    }])
}

#[tokio::test]
async fn primary_dispatch_success_never_consumes_or_builds_lazy_fallback()
-> Result<(), Box<dyn std::error::Error>> {
    use std::collections::HashMap;

    use bistre_protocol::{GenerationParams, ProviderDialect};

    use super::dispatch::{DispatchContext, dispatch_with_context};
    use super::lifecycle::AtomicStopSignal;
    use super::stream::{PreparedStream, StreamCompletionRequest};
    use super::wire_prep::{LazyFallbackBuilder, build_and_record_wire};
    use crate::attachment_upload::UploadedAttachmentRefs;
    use crate::privacy_policy::StreamRequestOptions;
    use crate::test_support::{MockServer, Scripted};

    let dir = tempfile::tempdir()?;
    let history = attachment_history(
        dir.path(),
        "lazy.png",
        "image/png",
        b"primary-only attachment bytes",
    )?;
    let server = MockServer::start(vec![Scripted::sse(
        "data: {\"event_type\":\"content.delta\",\"delta\":{\"type\":\"text\",\"text\":\"ok\"}}\n\n",
    )])
    .await?;
    let provider = crate::test_support::provider(ProviderDialect::GoogleGemini, server.base());
    let keys = crate::test_support::keys(&["k-test"]);
    let client = crate::providers::build_http_client()?;
    let options = StreamRequestOptions::default();
    let cancel_flag = AtomicStopSignal::new();
    let req = StreamCompletionRequest {
        client: &client,
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        system_prompt: "",
        history: &history,
        gen_params: GenerationParams::default(),
        data_dir: Some(dir.path()),
        options: &options,
        cancel_flag: &cancel_flag,
    };
    let prepared = PreparedStream {
        clean_model: "test-chat-model",
        base: server.base(),
        primary_key: "k-test",
        store_server_state: false,
        uploaded: UploadedAttachmentRefs::default(),
        extracted_files: HashMap::new(),
    };
    let wire = build_and_record_wire(&req, &prepared, &options).await?;
    let mut notices = Vec::new();
    let mut applied_heals = Vec::new();
    let mut started_at = None;
    let fallback_builder = LazyFallbackBuilder::new(&req, &prepared, &options);
    assert!(
        fallback_builder.is_some(),
        "gemini should have lazy fallback"
    );
    let mut ctx = DispatchContext {
        client: &client,
        keys: &keys,
        request_timeout: None,
        notices: &mut notices,
        applied_heals: &mut applied_heals,
        allow_heal_and_fallback: true,
        extracted_files: &prepared.extracted_files,
        started_at_out: &mut started_at,
        fallback_builder,
    };
    let _res = dispatch_with_context(wire, &mut ctx)
        .await
        .map_err(super::dispatch::DispatchFailure::into_error)?;
    assert!(
        ctx.fallback_builder.is_some(),
        "lazy fallback builder must stay untouched when primary succeeds"
    );
    let seen = server.finish().await;
    assert_eq!(seen.len(), 1);
    assert_eq!(
        seen.first().map(|r| r.path.as_str()),
        Some("/v1beta/interactions")
    );
    Ok(())
}

#[tokio::test]
async fn lazy_fallback_dispatches_gemini_generate_content_heal_telemetry()
-> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::{GenerationParams, ProviderDialect};
    use serde_json::json;

    use super::lifecycle::AtomicStopSignal;
    use super::stream::{StreamCompletionRequest, stream_completion};
    use crate::privacy_policy::StreamRequestOptions;
    use crate::test_support::{MockServer, Scripted};

    let dir = tempfile::tempdir()?;
    let payload = b"gemini fallback attachment content";
    let history = attachment_history(dir.path(), "memo.png", "image/png", payload)?;
    let expected_b64 = base64::Engine::encode(&base64::engine::general_purpose::STANDARD, payload);
    let gc_sse = "data: {\"candidates\":[{\"content\":{\"parts\":[{\"text\":\"Gemini fallback ok\"}]},\"finishReason\":\"STOP\"}]}\n\n";
    let server = MockServer::start(vec![
        Scripted::json(404, &json!({"error": {"message": "Not Found"}})),
        Scripted::sse(gc_sse),
    ])
    .await?;
    let provider = crate::test_support::provider(ProviderDialect::GoogleGemini, server.base());
    let client = crate::providers::build_http_client()?;
    let keys = crate::test_support::keys(&["k-test"]);
    let opts = StreamRequestOptions::default();
    let cancel_flag = AtomicStopSignal::new();
    let out = stream_completion(
        StreamCompletionRequest {
            client: &client,
            provider: &provider,
            keys: &keys,
            model: "test-chat-model",
            system_prompt: "",
            history: &history,
            gen_params: GenerationParams::default(),
            data_dir: Some(dir.path()),
            options: &opts,
            cancel_flag: &cancel_flag,
        },
        |_| {},
        |_| {},
    )
    .await?;
    assert_eq!(out.full_text, "Gemini fallback ok");
    assert!(
        out.applied_heals
            .contains(&crate::error_policy::HealEvent::FallbackGeminiGenerateContent)
    );
    let reqs = server.finish().await;
    assert_eq!(reqs.len(), 2);
    assert_eq!(
        reqs.first().map(|r| r.path.as_str()),
        Some("/v1beta/interactions")
    );
    assert!(reqs.get(1).is_some_and(|r| {
        r.path.contains(":streamGenerateContent")
            && String::from_utf8_lossy(&r.body).contains(&expected_b64)
    }));
    Ok(())
}

#[tokio::test]
async fn lazy_fallback_dispatches_openai_custom_base_chat_completions()
-> Result<(), Box<dyn std::error::Error>> {
    use bistre_protocol::{GenerationParams, ProviderDialect};
    use serde_json::json;

    use super::lifecycle::AtomicStopSignal;
    use super::stream::{StreamCompletionRequest, stream_completion};
    use crate::privacy_policy::StreamRequestOptions;
    use crate::test_support::{MockServer, Scripted};

    let dir = tempfile::tempdir()?;
    let history = attachment_history(
        dir.path(),
        "oai.txt",
        "text/plain",
        b"openai fallback content",
    )?;
    let chat_sse = "data: {\"choices\":[{\"delta\":{\"content\":\"Chat fallback ok\"},\"finish_reason\":\"stop\"}]}\n\ndata: [DONE]\n\n";
    let server = MockServer::start(vec![
        Scripted::json(404, &json!({"error": {"message": "Not Found"}})),
        Scripted::sse(chat_sse),
    ])
    .await?;
    let base = format!("{}/v1", server.base());
    let provider = crate::test_support::provider(ProviderDialect::OpenAi, &base);
    let client = crate::providers::build_http_client()?;
    let keys = crate::test_support::keys(&["k-test"]);
    let opts = StreamRequestOptions::default();
    let cancel_flag = AtomicStopSignal::new();
    let out = stream_completion(
        StreamCompletionRequest {
            client: &client,
            provider: &provider,
            keys: &keys,
            model: "test-chat-model",
            system_prompt: "",
            history: &history,
            gen_params: GenerationParams::default(),
            data_dir: Some(dir.path()),
            options: &opts,
            cancel_flag: &cancel_flag,
        },
        |_| {},
        |_| {},
    )
    .await?;
    assert_eq!(out.full_text, "Chat fallback ok");
    let reqs = server.finish().await;
    assert_eq!(reqs.len(), 2);
    assert_eq!(reqs.first().map(|r| r.path.as_str()), Some("/v1/responses"));
    assert_eq!(
        reqs.get(1).map(|r| r.path.as_str()),
        Some("/v1/chat/completions")
    );
    assert!(
        reqs.get(1)
            .is_some_and(|r| String::from_utf8_lossy(&r.body).contains("\"messages\""))
    );
    Ok(())
}

#[test]
fn current_thread_lazy_fallback_builder_offloads_attachment_io()
-> Result<(), Box<dyn std::error::Error>> {
    use std::collections::HashMap;

    use bistre_protocol::{GenerationParams, ProviderDialect};

    use super::lifecycle::AtomicStopSignal;
    use super::stream::{PreparedStream, StreamCompletionRequest};
    use super::wire_prep::LazyFallbackBuilder;
    use crate::attachment_upload::UploadedAttachmentRefs;
    use crate::off_worker::test_util::assert_runs_on_blocking_pool;
    use crate::privacy_policy::StreamRequestOptions;

    let dir = tempfile::tempdir()?;
    let payload = b"lazy fallback offloaded payload";
    let history = attachment_history(dir.path(), "fallback_offload.png", "image/png", payload)?;
    let provider = crate::test_support::provider(
        ProviderDialect::GoogleGemini,
        "https://generativelanguage.googleapis.com",
    );
    let keys = crate::test_support::keys(&["k-test"]);
    let client = crate::providers::build_http_client()?;
    let options = StreamRequestOptions::default();
    let cancel_flag = AtomicStopSignal::new();
    let req = StreamCompletionRequest {
        client: &client,
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        system_prompt: "",
        history: &history,
        gen_params: GenerationParams::default(),
        data_dir: Some(dir.path()),
        options: &options,
        cancel_flag: &cancel_flag,
    };
    let prepared = PreparedStream {
        clean_model: "test-chat-model",
        base: "https://generativelanguage.googleapis.com",
        primary_key: "k-test",
        store_server_state: false,
        uploaded: UploadedAttachmentRefs::default(),
        extracted_files: HashMap::new(),
    };
    let builder = LazyFallbackBuilder::new(&req, &prepared, &options)
        .ok_or("expected lazy fallback builder for Gemini")?;

    let fallback = assert_runs_on_blocking_pool(|| builder.build())??
        .ok_or("expected Gemini generateContent fallback wire")?;

    let expected_b64 = base64::Engine::encode(&base64::engine::general_purpose::STANDARD, payload);
    assert!(fallback.url.contains(":streamGenerateContent"));
    assert!(fallback.body_value().to_string().contains(&expected_b64));
    Ok(())
}

#[test]
fn hot_path_raw_exchange_token_count_never_reparse_wire_body_dom() -> std::io::Result<()> {
    let manifest_dir = Path::new(env!("CARGO_MANIFEST_DIR"));
    let guarded = [
        "src/providers/token_count.rs",
        "src/providers/raw_exchange.rs",
    ];
    let forbidden = [
        concat!(".to_", "value("),
        concat!("WireBody::to_", "value"),
        concat!("WireBody::Json", "Value"),
    ];
    let mut hits = Vec::new();
    for rel in guarded {
        let full = manifest_dir.join(rel);
        let content = bistre_protocol::read_bounded_to_string(&full, 16 * 1024 * 1024)?;
        let prod = content.split("#[cfg(test)]").next().unwrap_or(&content);
        for token in forbidden {
            if prod.contains(token) {
                hits.push(format!("{rel}: {token}"));
            }
        }
    }
    assert!(
        hits.is_empty(),
        "hot-path WireBody DOM round-trip regression found: {hits:?}"
    );
    Ok(())
}

async fn assert_future_completes_inline<T, Fut>(fut: Fut) -> Result<T, Box<dyn std::error::Error>>
where
    Fut: Future<Output = T>,
{
    use std::pin::Pin;
    use std::task::{Context, Poll, Waker};

    use crate::off_worker::test_util::BlockingPoolGate;

    let gate = BlockingPoolGate::acquire()?;
    let mut fut = Box::pin(fut);
    let waker = Waker::noop();
    let mut cx = Context::from_waker(waker);
    let first_poll = Pin::as_mut(&mut fut).poll(&mut cx);
    gate.release().await?;
    match first_poll {
        Poll::Ready(val) => Ok(val),
        Poll::Pending => {
            Err("future offloaded to the blocking pool instead of running inline".into())
        }
    }
}

fn assert_wire_bytes_equal(
    actual: &crate::privacy_policy::WireRequest,
    expected: &crate::privacy_policy::WireRequest,
) -> Result<(), Box<dyn std::error::Error>> {
    assert_eq!(actual.dialect, expected.dialect);
    assert_eq!(actual.url, expected.url);
    assert_eq!(actual.headers, expected.headers);
    let actual_bytes = actual
        .body
        .as_ref()
        .ok_or("missing actual wire body")?
        .as_json_bytes()?;
    let expected_bytes = expected
        .body
        .as_ref()
        .ok_or("missing expected wire body")?
        .as_json_bytes()?;
    assert_eq!(actual_bytes.as_ref(), expected_bytes.as_ref());
    Ok(())
}

fn text_and_tool_history() -> Vec<bistre_protocol::NodeRecord> {
    use bistre_protocol::{NodeRecord, NodeRole};
    use serde_json::json;

    vec![
        NodeRecord {
            id: "n_user_text".to_owned(),
            thread_id: "t_inline".to_owned(),
            parent_id: None,
            role: NodeRole::User,
            content: "Check status".to_owned(),
            provider_meta_json: Some(
                json!({
                    "origin": "human",
                    "context_attachments": [{
                        "kind": "file",
                        "label": "src/lib.rs",
                        "content": "pub fn ok() {}"
                    }]
                })
                .to_string(),
            ),
            created_at_ms: 1,
        },
        NodeRecord {
            id: "n_asst_call".to_owned(),
            thread_id: "t_inline".to_owned(),
            parent_id: Some("n_user_text".to_owned()),
            role: NodeRole::Assistant,
            content: String::new(),
            provider_meta_json: Some(
                json!({
                    "tool_calls": [{
                        "call_id": "call_1",
                        "name": "read_file",
                        "arguments_json": "{\"path\":\"a.txt\"}"
                    }]
                })
                .to_string(),
            ),
            created_at_ms: 2,
        },
        NodeRecord {
            id: "n_tool_out".to_owned(),
            thread_id: "t_inline".to_owned(),
            parent_id: Some("n_asst_call".to_owned()),
            role: NodeRole::Tool,
            content: "done".to_owned(),
            provider_meta_json: Some(
                json!({
                    "tool_result": {
                        "call_id": "call_1",
                        "name": "read_file",
                        "is_error": false,
                        "media_attachments": []
                    }
                })
                .to_string(),
            ),
            created_at_ms: 3,
        },
    ]
}

#[test]
fn pure_text_tool_turns_build_wire_inline_with_identical_bytes()
-> Result<(), Box<dyn std::error::Error>> {
    use std::collections::HashMap;

    use bistre_protocol::{GenerationParams, ProviderDialect};

    use super::lifecycle::AtomicStopSignal;
    use super::stream::{PreparedStream, StreamCompletionRequest};
    use super::wire_prep::{
        LazyFallbackBuilder, build_and_record_wire, prepare_attachment_metadata,
    };
    use crate::attachment_upload::UploadedAttachmentRefs;
    use crate::off_worker::test_util::run_with_single_blocking_thread;
    use crate::privacy_policy::StreamRequestOptions;
    use crate::request_body::{
        StreamFallbackInput, build_stream_fallback_request_full, build_stream_request_full,
    };

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let history = text_and_tool_history();
        let base = "https://proxy.example/v1";
        let provider = crate::test_support::provider(ProviderDialect::OpenAi, base);
        let keys = crate::test_support::keys(&["sk-test"]);
        let client = crate::providers::build_http_client()?;
        let options = StreamRequestOptions::default();
        let cancel_flag = AtomicStopSignal::new();
        let prepared = PreparedStream {
            clean_model: "test-chat-model",
            base,
            primary_key: "sk-test",
            store_server_state: false,
            uploaded: UploadedAttachmentRefs::default(),
            extracted_files: HashMap::new(),
        };

        for data_dir in [Some(dir.path()), None] {
            let req = StreamCompletionRequest {
                client: &client,
                provider: &provider,
                keys: &keys,
                model: "test-chat-model",
                system_prompt: "You are concise.",
                history: &history,
                gen_params: GenerationParams::default(),
                data_dir,
                options: &options,
                cancel_flag: &cancel_flag,
            };

            let (unsent, extracted) = assert_future_completes_inline(prepare_attachment_metadata(
                req.data_dir,
                req.history,
                &prepared.uploaded.refs,
                req.provider.dialect,
                false,
                None,
            ))
            .await??;
            assert!(unsent.is_empty() && extracted.is_empty());

            let wire =
                assert_future_completes_inline(build_and_record_wire(&req, &prepared, &options))
                    .await??;
            let expected_primary = build_stream_request_full(
                req.provider.dialect,
                prepared.base,
                prepared.clean_model,
                req.system_prompt,
                req.history,
                req.gen_params.clone(),
                prepared.store_server_state,
                req.data_dir,
                &prepared.uploaded.refs,
                &options,
            );
            assert_wire_bytes_equal(&wire, &expected_primary)?;

            let builder = LazyFallbackBuilder::new(&req, &prepared, &options)
                .ok_or("expected custom OpenAI base fallback builder")?;
            let fallback = assert_future_completes_inline(builder.build())
                .await??
                .ok_or("expected fallback wire request")?;
            let expected_fallback = build_stream_fallback_request_full(&StreamFallbackInput {
                dialect: req.provider.dialect,
                base: prepared.base,
                model: prepared.clean_model,
                system_prompt: req.system_prompt,
                history: req.history,
                gen_params: &req.gen_params,
                data_dir: req.data_dir,
                gemini_uris: &prepared.uploaded.refs,
                options: &options,
            })
            .ok_or("expected direct fallback wire request")?;
            assert_wire_bytes_equal(&fallback, &expected_fallback)?;
        }
        Ok(())
    })
}

#[test]
fn attachment_tool_media_generated_image_turns_offload_blocking()
-> Result<(), Box<dyn std::error::Error>> {
    use std::collections::HashMap;

    use bistre_protocol::{GenerationParams, NodeRecord, NodeRole, ProviderDialect};
    use serde_json::json;

    use super::lifecycle::AtomicStopSignal;
    use super::stream::{PreparedStream, StreamCompletionRequest};
    use super::wire_prep::{LazyFallbackBuilder, build_and_record_wire};
    use crate::attachment_upload::UploadedAttachmentRefs;
    use crate::off_worker::test_util::{
        assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
    };
    use crate::privacy_policy::StreamRequestOptions;

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let stored = crate::attachments::store_attachment_bytes(
            dir.path(),
            "capture.png".to_owned(),
            "image/png".to_owned(),
            b"png-bytes-for-offload",
        )?;
        let cases = [
            (
                ProviderDialect::OpenAi,
                "https://proxy.example/v1",
                vec![NodeRecord {
                    id: "n_user_att".to_owned(),
                    thread_id: "t_off".to_owned(),
                    parent_id: None,
                    role: NodeRole::User,
                    content: "Inspect".to_owned(),
                    provider_meta_json: Some(json!({ "attachments": [&stored] }).to_string()),
                    created_at_ms: 1,
                }],
            ),
            (
                ProviderDialect::OpenAi,
                "https://proxy.example/v1",
                vec![
                    NodeRecord {
                        id: "n_asst".to_owned(),
                        thread_id: "t_off".to_owned(),
                        parent_id: None,
                        role: NodeRole::Assistant,
                        content: String::new(),
                        provider_meta_json: Some(
                            json!({
                                "tool_calls": [{
                                    "call_id": "c1",
                                    "name": "screenshot",
                                    "arguments_json": "{}"
                                }]
                            })
                            .to_string(),
                        ),
                        created_at_ms: 1,
                    },
                    NodeRecord {
                        id: "n_tool_media".to_owned(),
                        thread_id: "t_off".to_owned(),
                        parent_id: Some("n_asst".to_owned()),
                        role: NodeRole::Tool,
                        content: "ok".to_owned(),
                        provider_meta_json: Some(
                            json!({
                                "tool_result": {
                                    "call_id": "c1",
                                    "name": "screenshot",
                                    "is_error": false,
                                    "media_attachments": [&stored]
                                }
                            })
                            .to_string(),
                        ),
                        created_at_ms: 2,
                    },
                ],
            ),
            (
                ProviderDialect::GoogleGemini,
                "https://generativelanguage.googleapis.com",
                vec![NodeRecord {
                    id: "n_gen_img".to_owned(),
                    thread_id: "t_off".to_owned(),
                    parent_id: None,
                    role: NodeRole::Assistant,
                    content: "Generated".to_owned(),
                    provider_meta_json: Some(json!({ "attachments": [&stored] }).to_string()),
                    created_at_ms: 1,
                }],
            ),
        ];

        let client = crate::providers::build_http_client()?;
        let keys = crate::test_support::keys(&["sk-test"]);
        let options = StreamRequestOptions::default();
        let cancel_flag = AtomicStopSignal::new();

        for (dialect, base, history) in cases {
            let provider = crate::test_support::provider(dialect, base);
            let req = StreamCompletionRequest {
                client: &client,
                provider: &provider,
                keys: &keys,
                model: "test-chat-model",
                system_prompt: "",
                history: &history,
                gen_params: GenerationParams::default(),
                data_dir: Some(dir.path()),
                options: &options,
                cancel_flag: &cancel_flag,
            };
            let prepared = PreparedStream {
                clean_model: "test-chat-model",
                base,
                primary_key: "sk-test",
                store_server_state: false,
                uploaded: UploadedAttachmentRefs::default(),
                extracted_files: HashMap::new(),
            };
            let wire = assert_future_runs_on_blocking_pool(build_and_record_wire(
                &req, &prepared, &options,
            ))
            .await??;
            assert!(wire.body.is_some());

            let builder = LazyFallbackBuilder::new(&req, &prepared, &options)
                .ok_or("expected fallback builder")?;
            let fallback = assert_future_runs_on_blocking_pool(builder.build()).await??;
            assert!(fallback.is_some());
        }
        Ok(())
    })
}

#[test]
fn chained_history_skip_runs_primary_inline_offloads_full() -> Result<(), Box<dyn std::error::Error>>
{
    use std::collections::HashMap;

    use bistre_protocol::{GenerationParams, NodeRecord, NodeRole, ProviderDialect};

    use super::lifecycle::AtomicStopSignal;
    use super::stream::{PreparedStream, StreamCompletionRequest};
    use super::wire_prep::{LazyFallbackBuilder, build_and_record_wire};
    use crate::attachment_upload::UploadedAttachmentRefs;
    use crate::off_worker::test_util::{
        assert_future_runs_on_blocking_pool, run_with_single_blocking_thread,
    };
    use crate::privacy_policy::StreamRequestOptions;
    use crate::request_body::build_stream_request_full;

    run_with_single_blocking_thread(|| async {
        let dir = tempfile::tempdir()?;
        let mut history = attachment_history(dir.path(), "old.png", "image/png", b"old-bytes")?;
        history.push(NodeRecord {
            id: "n_prev_asst".to_owned(),
            thread_id: "t_old.png".to_owned(),
            parent_id: Some("n_old.png".to_owned()),
            role: NodeRole::Assistant,
            content: "Saw it".to_owned(),
            provider_meta_json: None,
            created_at_ms: 1,
        });
        history.push(NodeRecord {
            id: "n_new_text".to_owned(),
            thread_id: "t_old.png".to_owned(),
            parent_id: Some("n_prev_asst".to_owned()),
            role: NodeRole::User,
            content: "Follow-up question".to_owned(),
            provider_meta_json: None,
            created_at_ms: 2,
        });

        let base = "https://proxy.example/v1";
        let provider = crate::test_support::provider(ProviderDialect::OpenAi, base);
        let keys = crate::test_support::keys(&["sk-test"]);
        let client = crate::providers::build_http_client()?;
        let options = StreamRequestOptions {
            previous_server_id: Some("resp_prev"),
            chain_first_new_index: 2,
            store: true,
            private_requests: false,
            ..StreamRequestOptions::default()
        };
        let cancel_flag = AtomicStopSignal::new();
        let req = StreamCompletionRequest {
            client: &client,
            provider: &provider,
            keys: &keys,
            model: "test-chat-model",
            system_prompt: "You are concise.",
            history: &history,
            gen_params: GenerationParams::default(),
            data_dir: Some(dir.path()),
            options: &options,
            cancel_flag: &cancel_flag,
        };
        let prepared = PreparedStream {
            clean_model: "test-chat-model",
            base,
            primary_key: "sk-test",
            store_server_state: true,
            uploaded: UploadedAttachmentRefs::default(),
            extracted_files: HashMap::new(),
        };

        let wire = assert_future_completes_inline(build_and_record_wire(&req, &prepared, &options))
            .await??;
        let expected = build_stream_request_full(
            req.provider.dialect,
            prepared.base,
            prepared.clean_model,
            req.system_prompt,
            req.history,
            req.gen_params.clone(),
            prepared.store_server_state,
            req.data_dir,
            &prepared.uploaded.refs,
            &options,
        );
        assert_wire_bytes_equal(&wire, &expected)?;

        let builder = LazyFallbackBuilder::new(&req, &prepared, &options)
            .ok_or("expected custom OpenAI base fallback builder")?;
        let fallback = assert_future_runs_on_blocking_pool(builder.build()).await??;
        assert!(fallback.is_some());
        Ok(())
    })
}
