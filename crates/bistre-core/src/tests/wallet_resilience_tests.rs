//! Verification tests for catalog tier/long-context pricing, Anthropic cache fallback,
//! pre-flight Wallet Shield surcharges, retry/backoff caps, cycle detection, manual
//! continuation seeding, and durable tool-intent journaling.

use std::collections::VecDeque;

use bistre_protocol::{
    DiagnosticKey, MoneyMicros, NodeRecord, NodeRole, ProviderDialect, RunStatus, ServiceTier,
    ThreadMode, UnattendedPolicy, UsageMetrics,
};
use bistre_storage::harness::{AgentRunUpdate, CreateAgentRunParams};
use bistre_storage::{StorageHandle, ToolIntentState};
use serde_json::json;

use crate::agent::{RETRY_WATCHDOG_MAX_WAIT_SECS, compute_backoff_wait_ms};
use crate::continuation::build_continuation_seed;
use crate::durability::{
    ToolReplaySafety, begin_tool_execution_intent, classify_tool_replay_safety,
    finish_tool_execution_intent,
};
use crate::egress_tests::{TestResult, chat_reply, diagnostics_until_finished, local_chat};
use crate::engine::stream_stitch::{
    canonical_tool_batch_signature, detect_tool_cycle, record_tool_batch_signature,
};
use crate::paid_tools::PaidTools;
use crate::provider_backoff::ProviderBackoff;
use crate::registry::{CatalogScope, ModelRates, PricingRegistry, parse_source};
use crate::replay_policy::StoredToolCall;
use crate::test_support::{MockServer, Scripted};
use crate::wallet::estimate_preflight_tool_and_tier_surcharge;

fn synthetic_tiered_catalog_rates() -> Option<ModelRates> {
    let raw = json!({
        "test-reasoning-model": {
            "litellm_provider": "openai",
            "input_cost_per_token": 0.000_002,
            "output_cost_per_token": 0.000_008,
            "input_cost_per_token_priority": 0.000_004,
            "output_cost_per_token_priority": 0.000_016,
            "input_cost_per_token_flex": 0.000_001,
            "output_cost_per_token_flex": 0.000_004,
            "input_cost_per_token_above_200k_tokens": 0.000_004,
            "output_cost_per_token_above_200k_tokens": 0.000_012
        }
    });
    let registry = PricingRegistry::new();
    registry.publish(parse_source("litellm", raw.to_string().as_bytes()));
    let snap = registry.snapshot();
    let scope = CatalogScope::of(&crate::test_support::provider(
        ProviderDialect::OpenAi,
        "https://api.openai.com/v1",
    ));
    snap.lookup(&scope, "test-reasoning-model")
}

#[test]
fn catalog_tier_multipliers_long_context_and_anthropic_cache_fallback() {
    let rates = synthetic_tiered_catalog_rates();
    assert!(rates.is_some());
    if let Some(r) = rates {
        // Stay below the 200K long-context threshold for standard/priority/flex tier assertions.
        let std_usage = UsageMetrics {
            input_tokens: 100_000,
            output_tokens: 50_000,
            ..UsageMetrics::default()
        };
        let prio_usage = UsageMetrics {
            priority_tier: true,
            ..std_usage
        };
        let flex_usage = UsageMetrics {
            flex_tier: true,
            ..std_usage
        };
        let long_usage = UsageMetrics {
            input_tokens: 250_000,
            output_tokens: 100_000,
            ..UsageMetrics::default()
        };
        assert_eq!(
            r.cost_for_dialect(ProviderDialect::OpenAi, &std_usage),
            Some(MoneyMicros::from_micros(600_000))
        );
        assert_eq!(
            r.cost_for_dialect(ProviderDialect::OpenAi, &prio_usage),
            Some(MoneyMicros::from_micros(1_200_000))
        );
        assert_eq!(
            r.cost_for_dialect(ProviderDialect::OpenAi, &flex_usage),
            Some(MoneyMicros::from_micros(300_000))
        );
        assert_eq!(
            r.cost_for_dialect(ProviderDialect::OpenAi, &long_usage),
            Some(MoneyMicros::from_micros(2_200_000))
        );

        let surcharge = estimate_preflight_tool_and_tier_surcharge(
            &ModelRates {
                per_search_micros: Some(10_000),
                ..r
            },
            100_000,
            50_000,
            PaidTools {
                search: true,
                ..PaidTools::default()
            },
            ServiceTier::Priority,
        );
        // Schema tokens (50k * $2/M = 100k) + search (10k) + priority delta (150k * $2/M = 300k).
        assert_eq!(surcharge, MoneyMicros::from_micros(410_000));
    }

    // Missing Anthropic cache-write pricing falls back to base input rate instead of $0.
    // On Anthropic, `cache_creation_input_tokens` is total (5m + 1h): 2k total = 1k 5m + 1k 1h.
    let anth_rates = ModelRates {
        input_per_mtok: 3_000_000,
        output_per_mtok: 15_000_000,
        ..ModelRates::default()
    };
    let anth_usage = UsageMetrics {
        input_tokens: 1_000,
        output_tokens: 1_000,
        cache_creation_input_tokens: 2_000,
        cache_creation_1h_input_tokens: 1_000,
        ..UsageMetrics::default()
    };
    assert_eq!(
        anth_rates.cost_for_dialect(ProviderDialect::Anthropic, &anth_usage),
        Some(MoneyMicros::from_micros(24_000))
    );
}

#[test]
fn retry_after_hints_are_clamped_and_backoff_scopes_per_provider_model_key() {
    let wait = compute_backoff_wait_ms(0, Some(600), 0, RETRY_WATCHDOG_MAX_WAIT_SECS, 7);
    assert!(wait.is_some());
    // Base wait clamped to 120s + at most 20% jitter (<= 144_000 ms).
    assert!(wait.is_some_and(|ms| (120_000..=144_000).contains(&ms)));

    let k1 = ProviderBackoff::scope_key("prov-a", "test-chat-model", Some("secret-key-1"));
    let k2 = ProviderBackoff::scope_key("prov-a", "test-reasoning-model", Some("secret-key-1"));
    let k3 = ProviderBackoff::scope_key("prov-a", "test-chat-model", Some("secret-key-2"));
    assert_ne!(k1, k2);
    assert_ne!(k1, k3);
    assert!(!k1.contains("secret-key-1"));
}

#[test]
fn canonical_tool_cycle_detector_catches_two_step_cycles_and_key_reordering() {
    let call = |name: &str, args: &str| {
        vec![StoredToolCall {
            call_id: "c1".to_owned(),
            name: name.to_owned(),
            arguments_json: args.to_owned(),
            thought_signature: None,
        }]
    };
    let sig_a1 = canonical_tool_batch_signature(&call("read", r#"{"b":2,"a":1}"#));
    let sig_a2 = canonical_tool_batch_signature(&call("read", r#"{"a": 1, "b": 2}"#));
    let sig_b = canonical_tool_batch_signature(&call("grep", r#"{"pattern":"x"}"#));
    assert_eq!(sig_a1, sig_a2);

    let mut hist = VecDeque::new();
    for s in [&sig_a1, &sig_b, &sig_a2, &sig_b] {
        assert!(!detect_tool_cycle(&hist, s));
        record_tool_batch_signature(&mut hist, s.clone());
    }
    assert!(detect_tool_cycle(&hist, &sig_a1));
}

#[test]
fn build_continuation_seed_rejects_parentless_node_and_preserves_provenance() -> TestResult {
    let parentless = NodeRecord {
        id: "a_orphan".to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: None,
        role: NodeRole::Assistant,
        content: "partial".to_owned(),
        provider_meta_json: None,
        created_at_ms: 10,
    };
    let err = build_continuation_seed(parentless)
        .err()
        .ok_or("expected parentless target error")?;
    assert_eq!(err.key, DiagnosticKey::InvalidInput);

    let valid = NodeRecord {
        id: "a_leaf".to_owned(),
        thread_id: "t1".to_owned(),
        parent_id: Some("u_parent".to_owned()),
        role: NodeRole::Assistant,
        content: "Half done".to_owned(),
        provider_meta_json: Some(
            json!({
                "truncated": true,
                "thinking_text": "thought",
                "input_tokens": 120,
                "output_tokens": 45,
                "server_state": { "response_id": "resp_1", "store_enabled": true },
                "origin": {
                    "dialect": "open_ai",
                    "provider_id": "p1",
                    "model_id": "test-reasoning-model",
                    "system_hash": "sh",
                    "tools_hash": "th"
                }
            })
            .to_string(),
        ),
        created_at_ms: 20,
    };
    let (parent_id, seed) = build_continuation_seed(valid)?;
    assert_eq!(parent_id, "u_parent");
    assert_eq!(seed.source_node_id, "a_leaf");
    assert!(seed.store_enabled);
    assert_eq!(seed.usage.input_tokens, 120);
    assert_eq!(
        seed.server_state.and_then(|s| s.response_id).as_deref(),
        Some("resp_1")
    );
    Ok(())
}

#[tokio::test]
async fn transport_retry_during_continuation_hop_preserves_progress_without_spending_hop_budget()
-> TestResult {
    let partial_eof = Scripted::sse(
        r#"data: {"choices":[{"delta":{"content":"First half. "}}]}

"#,
    );
    let transient_503 = Scripted::json(503, &json!({ "error": { "message": "temporary busy" } }))
        .with_header("Retry-After", "0");
    let server =
        MockServer::start(vec![partial_eof, transient_503, chat_reply("Second half.")]).await?;
    let chat = local_chat(&server).await?;
    let mut rx = chat.engine.subscribe_events();
    chat.engine
        .send_and_stream_reply(chat.thread_id.clone(), None, "Write two halves".to_owned())
        .await?;
    let diags = diagnostics_until_finished(&mut rx, &chat.thread_id).await?;
    let seen = server.finish().await;
    assert_eq!(seen.len(), 3);
    let auto_cont_count = diags
        .iter()
        .filter(|(k, _)| *k == DiagnosticKey::ProviderAutoContinuing)
        .count();
    assert_eq!(auto_cont_count, 1);
    let nodes = chat.engine.list_nodes(chat.thread_id.clone()).await?;
    let asst = nodes
        .iter()
        .rfind(|n| n.role == NodeRole::Assistant)
        .ok_or("missing assistant")?;
    assert_eq!(asst.content, "First half. Second half.");
    let runs = chat
        .engine
        .list_agent_runs(Some(chat.thread_id), false, 5)
        .await?;
    assert_eq!(runs.first().map(|r| r.status), Some(RunStatus::Completed));
    Ok(())
}

#[tokio::test]
async fn retry_run_now_returns_false_while_waiting_for_tasks() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let thread = engine
        .create_thread(None, "wait".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let run = engine.storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id.clone(),
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 8,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;
    engine.storage.update_agent_run(
        run.id,
        AgentRunUpdate {
            status: Some(RunStatus::WaitingForTasks),
            ..AgentRunUpdate::default()
        },
    )?;
    let woke = engine.retry_run_now(thread.id).await?;
    assert!(!woke);
    Ok(())
}

#[test]
fn durable_tool_intent_journal_records_lifecycle_and_safety_classification() -> TestResult {
    assert_eq!(
        classify_tool_replay_safety("read"),
        ToolReplaySafety::ReplaySafe
    );
    assert_eq!(
        classify_tool_replay_safety("shell"),
        ToolReplaySafety::NonIdempotent
    );
    let dir = tempfile::tempdir()?;
    let storage = StorageHandle::open(dir.path().join("intent.sqlite"))?;
    let thread = storage.create_thread(None, "intents", ThreadMode::Act, None, None)?;
    let run = storage.create_agent_run(CreateAgentRunParams {
        thread_id: thread.id,
        parent_run_id: None,
        root_node_id: None,
        mode: ThreadMode::Act,
        max_steps: 8,
        unattended_policy: UnattendedPolicy::PauseAndNotify,
        worktree_path: None,
    })?;

    let read_safe = begin_tool_execution_intent(&storage, &run.id, "c_read", "read", 100)?;
    assert!(read_safe);
    finish_tool_execution_intent(&storage, &run.id, "c_read", ToolIntentState::Completed, 200);

    let shell_safe = begin_tool_execution_intent(&storage, &run.id, "c_shell", "shell", 300)?;
    assert!(!shell_safe);
    finish_tool_execution_intent(
        &storage,
        &run.id,
        "c_shell",
        ToolIntentState::Indeterminate,
        400,
    );

    let intents = storage.list_tool_execution_intents(&run.id)?;
    assert_eq!(intents.len(), 2);
    assert!(intents.iter().any(|i| i.tool_call_id == "c_read"
        && i.replay_safe
        && i.state == ToolIntentState::Completed));
    assert!(intents.iter().any(|i| {
        i.tool_call_id == "c_shell" && !i.replay_safe && i.state == ToolIntentState::Indeterminate
    }));
    Ok(())
}
