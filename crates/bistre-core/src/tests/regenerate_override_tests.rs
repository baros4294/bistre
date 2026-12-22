//! Engine-level tests for ephemeral per-run provider/model overrides during regeneration.

use std::time::Duration;

use bistre_protocol::{
    DiagnosticKey, EngineEvent, NodeRole, ProviderDialect, ProviderPatch, ThreadPatch,
};
use tokio::sync::broadcast;

use crate::test_support::{MockServer, Scripted};
use crate::tests::wallet_flow_tests::{TestResult, paid_chat, set_daily_ceiling};

const EVENT_WAIT: Duration = Duration::from_secs(15);

fn sse_reply(text: &str) -> Scripted {
    let chunk = serde_json::json!({
        "choices": [{ "delta": { "content": text }, "finish_reason": "stop" }]
    });
    Scripted::sse(format!("data: {chunk}\n\ndata: [DONE]\n\n"))
}

async fn wait_for_run_finish(
    rx: &mut broadcast::Receiver<EngineEvent>,
    thread_id: &str,
) -> TestResult {
    let deadline = tokio::time::Instant::now() + EVENT_WAIT;
    loop {
        if let EngineEvent::RunFinished { thread_id: t, .. } =
            tokio::time::timeout_at(deadline, rx.recv()).await??
            && t == thread_id
        {
            return Ok(());
        }
    }
}

#[tokio::test]
async fn regenerate_with_model_override_targets_override_and_preserves_thread_summary() -> TestResult
{
    let server = MockServer::start(vec![sse_reply("override reply")]).await?;
    let chat = paid_chat(&server, "test-chat-model").await?;
    let alt = chat
        .engine
        .create_provider(
            "Alt Provider".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            "test-reasoning-model".to_owned(),
            "anthropic".to_owned(),
            String::new(),
            Some("sk-alt-override".to_owned()),
        )
        .await?;
    chat.engine
        .set_kv_meta(
            format!("provider.adv:{}", alt.id),
            r#"{"allowInsecureHttp":true}"#.to_owned(),
        )
        .await?;

    let user = chat
        .engine
        .append_node(
            chat.thread_id.clone(),
            None,
            NodeRole::User,
            "compare models".to_owned(),
            None,
        )
        .await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .regenerate_reply_guided(
            chat.thread_id.clone(),
            user.id.clone(),
            String::new(),
            Some(alt.id.clone()),
            Some("test-reasoning-model".to_owned()),
        )
        .await?;
    wait_for_run_finish(&mut rx, &chat.thread_id).await?;

    let captured = server.finish().await;
    let first_req = captured.first().ok_or("expected captured request")?;
    assert_eq!(captured.len(), 1);
    let body: serde_json::Value = serde_json::from_slice(&first_req.body)?;
    assert_eq!(
        body.get("model").and_then(serde_json::Value::as_str),
        Some("test-reasoning-model")
    );
    let auth = first_req
        .headers
        .iter()
        .find(|(k, _)| k.eq_ignore_ascii_case("authorization"))
        .map(|(_, v)| v.as_str());
    assert_eq!(auth, Some("Bearer sk-alt-override"));

    let nodes = chat.engine.list_nodes(chat.thread_id.clone()).await?;
    let reply = nodes
        .iter()
        .find(|n| n.role == NodeRole::Assistant)
        .ok_or("expected assistant reply node")?;
    let meta: serde_json::Value = serde_json::from_str(
        reply
            .provider_meta_json
            .as_deref()
            .ok_or("expected provider_meta_json")?,
    )?;
    assert_eq!(
        meta.get("model_id").and_then(serde_json::Value::as_str),
        Some("test-reasoning-model")
    );
    assert_eq!(
        meta.get("provider_name")
            .and_then(serde_json::Value::as_str),
        Some("Alt Provider")
    );

    let threads = chat.engine.list_threads(None).await?;
    let thread = threads
        .iter()
        .find(|t| t.id == chat.thread_id)
        .ok_or("expected thread summary")?;
    assert_eq!(
        thread.provider_id_override.as_deref(),
        Some(chat.provider_id.as_str())
    );
    assert_eq!(thread.model_id_override.as_deref(), Some("test-chat-model"));
    Ok(())
}

#[tokio::test]
async fn regenerate_with_unavailable_override_fails_closed_without_fallback() -> TestResult {
    let server = MockServer::start(vec![]).await?;
    let chat = paid_chat(&server, "test-chat-model").await?;
    let disabled = chat
        .engine
        .create_provider(
            "Disabled".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            "test-reasoning-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("sk-disabled".to_owned()),
        )
        .await?;
    chat.engine
        .update_provider(
            disabled.id.clone(),
            ProviderPatch {
                is_enabled: Some(false),
                ..ProviderPatch::default()
            },
        )
        .await?;
    let unconfigured = chat
        .engine
        .create_provider(
            "No Key".to_owned(),
            ProviderDialect::OpenAi,
            "https://unconfigured.test/v1".to_owned(),
            "test-reasoning-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            None,
        )
        .await?;
    let user = chat
        .engine
        .append_node(
            chat.thread_id.clone(),
            None,
            NodeRole::User,
            "hello".to_owned(),
            None,
        )
        .await?;

    for bad_provider in [disabled.id, unconfigured.id, "missing-provider".to_owned()] {
        let err = chat
            .engine
            .regenerate_reply_guided(
                chat.thread_id.clone(),
                user.id.clone(),
                String::new(),
                Some(bad_provider),
                Some("test-reasoning-model".to_owned()),
            )
            .await
            .err()
            .ok_or("expected unavailable override to fail closed")?;
        assert_eq!(err.key, DiagnosticKey::ProviderPinnedUnavailable);
    }

    assert!(
        server.finish().await.is_empty(),
        "no fallback request may be sent when override is unavailable"
    );
    Ok(())
}

#[tokio::test]
async fn regenerate_with_paid_override_enforces_wallet_shield() -> TestResult {
    let server = MockServer::start(vec![]).await?;
    let chat = paid_chat(&server, "test-chat-model").await?;
    let local = chat
        .engine
        .create_provider(
            "Local".to_owned(),
            ProviderDialect::CustomOpenAi,
            format!("{}/v1", server.base()),
            "test-local-model".to_owned(),
            "ollama".to_owned(),
            String::new(),
            None,
        )
        .await?;
    chat.engine
        .update_thread(
            chat.thread_id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(local.id.clone())),
                model_id_override: Some(Some("test-local-model".to_owned())),
                ..ThreadPatch::default()
            },
        )
        .await?;
    set_daily_ceiling(&chat.engine, 0).await?;

    let user = chat
        .engine
        .append_node(
            chat.thread_id.clone(),
            None,
            NodeRole::User,
            "budget check".to_owned(),
            None,
        )
        .await?;
    let err = chat
        .engine
        .regenerate_reply_guided(
            chat.thread_id.clone(),
            user.id,
            String::new(),
            Some(chat.provider_id.clone()),
            Some("test-chat-model".to_owned()),
        )
        .await
        .err()
        .ok_or("expected wallet shield error for paid override")?;
    assert_eq!(err.key, DiagnosticKey::WalletCeilingExceeded);

    let threads = chat.engine.list_threads(None).await?;
    let thread = threads
        .iter()
        .find(|t| t.id == chat.thread_id)
        .ok_or("expected thread summary")?;
    assert_eq!(
        thread.provider_id_override.as_deref(),
        Some(local.id.as_str())
    );
    assert_eq!(
        thread.model_id_override.as_deref(),
        Some("test-local-model")
    );
    assert!(server.finish().await.is_empty());
    Ok(())
}
