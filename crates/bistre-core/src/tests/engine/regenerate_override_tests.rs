//! Engine-level tests for ephemeral per-run provider/model overrides during regeneration.

use std::time::Duration;

use bistre_protocol::{
    DiagnosticKey, EngineEvent, NodeRole, ProviderDialect, ProviderPatch, ThreadPatch,
    ThreadSummary,
};
use tokio::sync::broadcast;

use crate::test_support::{MockServer, Scripted};
use crate::tests::wallet_flow_tests::{PaidChat, TestResult, paid_chat, set_daily_ceiling};

fn sse_reply(text: &str) -> Scripted {
    let chunk = serde_json::json!({
        "choices": [{ "delta": { "content": text }, "finish_reason": "stop" }]
    });
    Scripted::sse(format!("data: {chunk}\n\ndata: [DONE]\n\n"))
}

async fn append_user_msg(
    chat: &PaidChat,
    text: &str,
) -> Result<String, Box<dyn std::error::Error>> {
    Ok(chat
        .engine
        .append_node(
            chat.thread_id.clone(),
            None,
            NodeRole::User,
            text.to_owned(),
            None,
        )
        .await?
        .id)
}

async fn add_provider(
    chat: &PaidChat,
    name: &str,
    dialect: ProviderDialect,
    url: String,
    model: &str,
    key: Option<&str>,
) -> Result<String, Box<dyn std::error::Error>> {
    Ok(chat
        .engine
        .create_provider(
            name.to_owned(),
            dialect,
            url,
            model.to_owned(),
            "openai".to_owned(),
            String::new(),
            key.map(str::to_owned),
        )
        .await?
        .id)
}

async fn regen(
    chat: &PaidChat,
    user_id: String,
    provider: &str,
    model: &str,
) -> Result<String, bistre_protocol::BistreError> {
    chat.engine
        .regenerate_reply_guided(
            chat.thread_id.clone(),
            user_id,
            String::new(),
            Some(provider.to_owned()),
            Some(model.to_owned()),
        )
        .await
}

async fn find_thread(chat: &PaidChat) -> Result<ThreadSummary, Box<dyn std::error::Error>> {
    chat.engine
        .list_threads(None)
        .await?
        .into_iter()
        .find(|t| t.id == chat.thread_id)
        .ok_or_else(|| "expected thread summary".into())
}

async fn wait_for_run_finish(rx: &mut broadcast::Receiver<EngineEvent>, tid: &str) -> TestResult {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    loop {
        if let EngineEvent::RunFinished { thread_id, .. } =
            tokio::time::timeout_at(deadline, rx.recv()).await??
            && thread_id == tid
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
    let alt_id = add_provider(
        &chat,
        "Alt Provider",
        ProviderDialect::CustomOpenAi,
        format!("{}/v1", server.base()),
        "test-reasoning-model",
        Some("sk-alt-override"),
    )
    .await?;
    chat.engine
        .set_kv_meta(
            format!("provider.adv:{alt_id}"),
            r#"{"allowInsecureHttp":true}"#.to_owned(),
        )
        .await?;

    let user_id = append_user_msg(&chat, "compare models").await?;
    let mut rx = chat.engine.subscribe_events();
    regen(&chat, user_id, &alt_id, "test-reasoning-model").await?;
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
        .ok_or("expected reply")?;
    let meta: serde_json::Value =
        serde_json::from_str(reply.provider_meta_json.as_deref().ok_or("expected meta")?)?;
    assert_eq!(
        meta.get("model_id").and_then(serde_json::Value::as_str),
        Some("test-reasoning-model")
    );
    assert_eq!(
        meta.get("provider_name")
            .and_then(serde_json::Value::as_str),
        Some("Alt Provider")
    );

    let thread = find_thread(&chat).await?;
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
    let disabled_id = add_provider(
        &chat,
        "Disabled",
        ProviderDialect::CustomOpenAi,
        format!("{}/v1", server.base()),
        "test-reasoning-model",
        Some("sk-disabled"),
    )
    .await?;
    chat.engine
        .update_provider(
            disabled_id.clone(),
            ProviderPatch {
                is_enabled: Some(false),
                ..ProviderPatch::default()
            },
        )
        .await?;
    let unconfigured_id = add_provider(
        &chat,
        "No Key",
        ProviderDialect::OpenAi,
        "https://unconfigured.test/v1".to_owned(),
        "test-reasoning-model",
        None,
    )
    .await?;
    let user_id = append_user_msg(&chat, "hello").await?;

    for bad_provider in [disabled_id, unconfigured_id, "missing-provider".to_owned()] {
        let err = regen(
            &chat,
            user_id.clone(),
            &bad_provider,
            "test-reasoning-model",
        )
        .await
        .err()
        .ok_or("expected unavailable override to fail closed")?;
        assert_eq!(err.key, DiagnosticKey::ProviderPinnedUnavailable);
    }

    assert!(
        server.finish().await.is_empty(),
        "no fallback request may be sent"
    );
    Ok(())
}

#[tokio::test]
async fn regenerate_with_paid_override_enforces_wallet_shield() -> TestResult {
    let server = MockServer::start(vec![]).await?;
    let chat = paid_chat(&server, "test-chat-model").await?;
    let local_id = add_provider(
        &chat,
        "Local",
        ProviderDialect::CustomOpenAi,
        format!("{}/v1", server.base()),
        "test-local-model",
        None,
    )
    .await?;
    chat.engine
        .update_thread(
            chat.thread_id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(local_id.clone())),
                model_id_override: Some(Some("test-local-model".to_owned())),
                ..ThreadPatch::default()
            },
        )
        .await?;
    set_daily_ceiling(&chat.engine, 0).await?;

    let user_id = append_user_msg(&chat, "budget check").await?;
    let err = regen(&chat, user_id, &chat.provider_id, "test-chat-model")
        .await
        .err()
        .ok_or("expected wallet shield error for paid override")?;
    assert_eq!(err.key, DiagnosticKey::WalletCeilingExceeded);

    let thread = find_thread(&chat).await?;
    assert_eq!(
        thread.provider_id_override.as_deref(),
        Some(local_id.as_str())
    );
    assert_eq!(
        thread.model_id_override.as_deref(),
        Some("test-local-model")
    );
    assert!(server.finish().await.is_empty());
    Ok(())
}
