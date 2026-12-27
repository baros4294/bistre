use std::collections::HashMap;
use std::sync::Arc;

use bistre_protocol::{
    DiagnosticKey, NodeRole, ProviderDialect, ThreadMode, ThreadPatch, ToolRiskTier,
};
use bistre_storage::StorageHandle;
use serde_json::{Value, json};

use super::{
    DEFAULT_TITLE_PROMPT, TITLE_MAX_OUTPUT_TOKENS, sanitize_generated_title, title_prompt,
};
use crate::InProcessEngine;
use crate::catalog::utility_chat::TRANSLATE_PROMPT;
use crate::test_support::{MockServer, Scripted, ScriptedBody, prompt_rule_breaks};

type TestResult = Result<(), Box<dyn std::error::Error>>;

#[test]
fn built_in_prompts_follow_the_prompt_rules() {
    for prompt in [DEFAULT_TITLE_PROMPT, TRANSLATE_PROMPT] {
        assert_eq!(prompt_rule_breaks(prompt), Vec::<String>::new(), "{prompt}");
    }
}

#[test]
fn title_prompt_uses_default_when_empty_and_custom_when_set() {
    assert_eq!(title_prompt(""), DEFAULT_TITLE_PROMPT);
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
    chat.engine.pricing().publish(vec![CatalogEntry {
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

#[test]
fn ask_user_validates_inputs() -> TestResult {
    use crate::catalog::utility_tools::{ASK_USER_RESULT, dispatch};
    let c = |n, a| dispatch(n, &a, false);
    let out = c(
        "ask_user",
        json!({"question": "Proceed?", "options": ["Yes", "No"]}),
    )?;
    assert!(out.ok);
    assert_eq!(out.output_text, ASK_USER_RESULT);
    assert!(c("ask_user", json!({"question": "   "})).is_err());
    assert!(
        c(
            "ask_user",
            json!({"question": "P", "options": ["1","2","3","4","5"]})
        )
        .is_err()
    );
    assert!(c("calc_eval", json!({"expression": "1+1"})).is_err());
    assert!(c("dice_roll", json!({"notation": "2d6"})).is_err());
    assert!(c("todo_write", json!({"items": []})).is_err());
    Ok(())
}

#[test]
fn exit_plan_mode_validates_plan_only() -> TestResult {
    use crate::catalog::utility_tools::{EXIT_PLAN_MODE_RESULT, collect_builtin_schemas, dispatch};
    let args = json!({"title": "Refactor plan", "summary": "1. Read\n2. Edit"});
    assert!(dispatch("exit_plan_mode", &args, false).is_err());
    let out = dispatch("exit_plan_mode", &args, true)?;
    assert!(out.ok);
    assert_eq!(out.risk_tier, ToolRiskTier::Tier0ReadOnly);
    assert_eq!(out.summary, "Refactor plan");
    assert_eq!(out.output_text, EXIT_PLAN_MODE_RESULT);
    assert!(dispatch("exit_plan_mode", &json!({"summary": "   "}), true).is_err());
    assert!(
        dispatch(
            "exit_plan_mode",
            &json!({"summary": "ok", "title": 42}),
            true
        )
        .is_err()
    );

    let dir = tempfile::tempdir()?;
    let db = StorageHandle::open(dir.path().join("plan_tools.sqlite"))?;
    let perms = HashMap::new();
    let act = collect_builtin_schemas(&db, ThreadMode::Act, true, false, false, &perms);
    let plan = collect_builtin_schemas(&db, ThreadMode::Plan, true, false, false, &perms);
    let has = |l: &[Value], n: &str| {
        l.iter()
            .any(|s| s.get("name").and_then(Value::as_str) == Some(n))
    };
    assert!(!has(&act, "exit_plan_mode"));
    assert!(has(&plan, "exit_plan_mode"));
    assert!(!has(&plan, "edit"));
    Ok(())
}

fn spawn_yield_ticker(
    done: Arc<std::sync::atomic::AtomicBool>,
) -> (
    Arc<std::sync::atomic::AtomicUsize>,
    tokio::task::JoinHandle<()>,
) {
    let ticks = Arc::new(std::sync::atomic::AtomicUsize::new(0));
    let t_ticks = Arc::clone(&ticks);
    let handle = tokio::spawn(async move {
        while !done.load(std::sync::atomic::Ordering::Relaxed) {
            tokio::task::yield_now().await;
            t_ticks.fetch_add(1, std::sync::atomic::Ordering::Relaxed);
        }
    });
    (ticks, handle)
}

fn gemini_text_sse(text: &str) -> Scripted {
    Scripted::sse(format!(
        "data: {{\"event_type\":\"step.delta\",\"delta\":{{\"type\":\"text\",\"text\":\"{text}\"}}}}\n\n\
         data: {{\"event_type\":\"interaction.completed\",\"interaction\":{{\"id\":\"i_u\",\"usage\":{{\"total_input_tokens\":10,\"total_output_tokens\":5}}}}}}\n\n"
    ))
}

#[tokio::test(flavor = "current_thread")]
async fn utility_title_and_translate_run_blocking_io_off_worker() -> TestResult {
    use std::sync::atomic::{AtomicBool, Ordering};

    let server = MockServer::start(vec![
        gemini_text_sse("Offloaded Title"),
        gemini_text_sse("Bonjour le monde"),
    ])
    .await?;
    let (_dir, engine, thread_id) = gemini_engine_with_thread(&server).await?;
    let user_node = engine
        .storage
        .list_nodes(&thread_id)?
        .into_iter()
        .next()
        .ok_or("expected user node")?;

    let done = Arc::new(AtomicBool::new(false));
    let (ticks, ticker) = spawn_yield_ticker(Arc::clone(&done));
    let titled = engine.generate_thread_title_inner(&thread_id).await?;
    let translated = engine
        .translate_node_inner(&thread_id, &user_node.id, Some("French"))
        .await?;
    done.store(true, Ordering::Relaxed);
    ticker.await?;

    assert_eq!(titled.title, "Offloaded Title");
    assert_eq!(translated.content, "Bonjour le monde");
    assert!(ticks.load(Ordering::Relaxed) >= 2);
    server.finish().await;
    Ok(())
}

#[tokio::test(flavor = "current_thread")]
async fn chat_action_rpcs_run_blocking_io_off_worker() -> TestResult {
    use std::sync::atomic::{AtomicBool, Ordering};

    let server = MockServer::start(vec![
        gemini_text_sse("Side answer text"),
        gemini_text_sse("Drafted follow-up"),
    ])
    .await?;
    let (_dir, engine, thread_id) = gemini_engine_with_thread(&server).await?;
    let user_node = engine
        .storage
        .list_nodes(&thread_id)?
        .into_iter()
        .next()
        .ok_or("expected user node")?;
    let reply = engine.storage.append_node(
        thread_id.clone(),
        Some(user_node.id),
        NodeRole::Assistant,
        "Original reply".to_owned(),
        Some(json!({"provider_id": "p1", "model_id": "m1"}).to_string()),
    )?;

    let done = Arc::new(AtomicBool::new(false));
    let (ticks, ticker) = spawn_yield_ticker(Arc::clone(&done));
    let edited = engine
        .edit_reply(
            thread_id.clone(),
            reply.id.clone(),
            "Edited reply".to_owned(),
        )
        .await?;
    let answer = engine
        .ask_side_question(thread_id.clone(), "What is WAL?".to_owned())
        .await?;
    let draft = engine
        .draft_next_message(thread_id.clone(), "Ask for benchmarks".to_owned())
        .await?;
    done.store(true, Ordering::Relaxed);
    ticker.await?;

    assert_eq!(edited.content, "Edited reply");
    assert_eq!(answer, "Side answer text");
    assert_eq!(draft, "Drafted follow-up");
    assert!(ticks.load(Ordering::Relaxed) >= 3);
    server.finish().await;
    Ok(())
}
