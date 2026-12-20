use std::sync::Arc;

use bistre_protocol::{DiagnosticKey, NodeRole, ProviderDialect, ThreadMode, ThreadPatch};
use serde_json::json;

use super::{
    DEFAULT_TITLE_PROMPT, STORED_OLD_TITLE_PROMPT, SUMMARY_SYSTEM_PROMPT, TITLE_MAX_OUTPUT_TOKENS,
    TRANSLATE_PROMPT, sanitize_generated_title, title_prompt,
};
use crate::InProcessEngine;
use crate::test_support::{MockServer, Scripted, ScriptedBody, prompt_rule_breaks};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn built_in_prompts_follow_the_prompt_rules() {
    for prompt in [
        DEFAULT_TITLE_PROMPT,
        TRANSLATE_PROMPT,
        SUMMARY_SYSTEM_PROMPT,
    ] {
        assert_eq!(prompt_rule_breaks(prompt), Vec::<String>::new(), "{prompt}");
    }
}

#[test]
fn a_stored_copy_of_the_old_title_prompt_sends_the_built_in_one() {
    assert_eq!(title_prompt(STORED_OLD_TITLE_PROMPT), DEFAULT_TITLE_PROMPT);
    assert_eq!(title_prompt("  "), DEFAULT_TITLE_PROMPT);
    assert_eq!(
        title_prompt(" Name it in two words. "),
        "Name it in two words."
    );
}

#[test]
fn sanitize_generated_title_strips_quotes_headings_and_trailing_punctuation() {
    assert_eq!(
        sanitize_generated_title("## \"Rust async error handling.\"\nExtra line"),
        "Rust async error handling"
    );
    assert_eq!(
        sanitize_generated_title("  `Fixing SQLite WAL lock!`  "),
        "Fixing SQLite WAL lock"
    );
    assert_eq!(
        sanitize_generated_title(&"a".repeat(100)).chars().count(),
        60
    );
}

async fn gemini_engine_with_thread(
    server: &MockServer,
) -> Result<(tempfile::TempDir, Arc<InProcessEngine>, String), Box<dyn std::error::Error>> {
    let dir = tempfile::tempdir()?;
    let engine =
        InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let prov = engine
        .create_provider(
            "Mock Gemini".to_owned(),
            ProviderDialect::GoogleGemini,
            server.base().to_owned(),
            "models/gemini-title-test".to_owned(),
            "gemini".to_owned(),
            String::new(),
            Some("test-key".to_owned()),
        )
        .await?;
    let thread = engine
        .create_thread(None, "New chat".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(prov.id)),
                model_id_override: Some(Some("models/gemini-title-test".to_owned())),
                ..ThreadPatch::default()
            },
        )
        .await?;
    engine.storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "How does SQLite WAL mode improve concurrent reads?".to_owned(),
        None,
    )?;
    Ok((dir, engine, thread.id))
}

#[tokio::test]
async fn gemini_title_generation_uses_step_list_1024_budget_and_succeeds_first_try() -> TestResult {
    let sse = concat!(
        "data: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"thought_summary\",\"content\":{\"text\":\"Picking concise topic\"}}}\n\n",
        "data: {\"event_type\":\"step.delta\",\"delta\":{\"type\":\"text\",\"text\":\"SQLite WAL Concurrent Reads\"}}\n\n",
        "data: {\"event_type\":\"interaction.completed\",\"interaction\":{\"id\":\"i_t1\",\"usage\":{\"total_input_tokens\":24,\"total_output_tokens\":12,\"total_thought_tokens\":8}}}\n\n",
    );
    let server = MockServer::start(vec![Scripted::sse(sse)]).await?;

    let (_dir, engine, thread_id) = gemini_engine_with_thread(&server).await?;
    let updated = engine.generate_thread_title_inner(&thread_id).await?;
    assert_eq!(updated.title, "SQLite WAL Concurrent Reads");

    let recorded = server.finish().await;
    let [req] = recorded.as_slice() else {
        return Err(format!("expected 1 request, got {}", recorded.len()).into());
    };
    assert_eq!(req.path, "/v1beta/interactions");
    let body = req.body_json()?;
    assert_eq!(body.get("model"), Some(&json!("gemini-title-test")));
    assert_eq!(body.get("store"), Some(&json!(false)));
    assert_eq!(body.pointer("/input/0/type"), Some(&json!("user_input")));
    assert_eq!(
        body.pointer("/generation_config/max_output_tokens"),
        Some(&json!(TITLE_MAX_OUTPUT_TOKENS))
    );
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn hanging_title_generation_times_out_cleanly_at_30s() -> TestResult {
    let server = MockServer::start(vec![Scripted {
        status: 200,
        headers: vec![("Content-Type".to_owned(), "text/event-stream".to_owned())],
        body: ScriptedBody::PartialThenHang(b": keep-alive\n\n".to_vec()),
    }])
    .await?;

    let (_dir, engine, thread_id) = gemini_engine_with_thread(&server).await?;
    let err = engine
        .generate_thread_title_inner(&thread_id)
        .await
        .err()
        .ok_or("expected title_timeout error")?;
    assert_eq!(err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(err.detail_code.as_deref(), Some("title_timeout"));
    Ok(())
}

/// Paid title generation that hangs after streaming partial output times out at 30s and
/// settles estimated input + partial output spend into `wallet_ledger` (never releasing at `$0`).
#[tokio::test(start_paused = true)]
async fn hanging_paid_title_generation_settles_estimated_spend_on_timeout() -> TestResult {
    use crate::registry::{CatalogEntry, ModelExtras, ModelRates};
    use crate::wallet_flow_tests::paid_chat;

    let partial =
        b"data: {\"choices\":[{\"delta\":{\"content\":\"Partial title chunk\"}}]}\n\n".to_vec();
    let server = MockServer::start(vec![Scripted {
        status: 200,
        headers: vec![("Content-Type".to_owned(), "text/event-stream".to_owned())],
        body: ScriptedBody::PartialThenHang(partial),
    }])
    .await?;
    let chat = paid_chat(&server, "test-chat-model").await?;
    chat.engine.pricing.publish(vec![CatalogEntry {
        namespace: None,
        id: "test-chat-model".to_owned(),
        rates: ModelRates {
            input_per_mtok: 1_000_000,
            output_per_mtok: 2_000_000,
            ..ModelRates::default()
        },
        extras: ModelExtras::default(),
    }]);
    chat.engine.storage.append_node(
        chat.thread_id.clone(),
        None,
        NodeRole::User,
        "Explain SQLite WAL checkpointing in detail.".to_owned(),
        None,
    )?;

    let err = chat
        .engine
        .generate_thread_title_inner(&chat.thread_id)
        .await
        .err()
        .ok_or("expected title_timeout error")?;
    assert_eq!(err.key, DiagnosticKey::ProviderStreamInterrupted);
    assert_eq!(err.detail_code.as_deref(), Some("title_timeout"));
    let settled = chat.engine.storage.sum_wallet_spend_micros()?.as_micros();
    assert!(
        settled > 0,
        "timeout must settle estimated input + partial output spend"
    );
    Ok(())
}
