//! Deterministic multi-step replay evaluation suite for immutable prompt prefixes,
//! tool compaction fidelity, live `context_prune(fold)` DAG chaining, Gemini explicit cache
//! lifecycle, and cache usage accounting.

use std::sync::{Arc, Mutex};

use bistre_core::cache_eval::{
    AuthMode, KeyRing, ReplayContext, TurnOriginMeta, build_eval_request_body,
    cache_ratio_from_rates, can_replay_opaque_reasoning, eval_http_client, gemini_cache,
    latest_prompt_cache_hit_pct, prompt_tokens_for_dialect, scaled_keep_recent_tokens,
    wire_tools_with_deferred_mcp,
};
use bistre_core::{
    InProcessEngine, TurnToolCompactionPolicy, VaultKey, compact_tool_outputs_for_turn,
    compact_tool_outputs_with_policy,
};
use bistre_protocol::{
    AppSettings, EngineEvent, NodeRecord, NodeRole, ProviderDialect, ThreadMode, TrustPreset,
    UsageMetrics,
};
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

const TEST_CHAT_MODEL: &str = "test-chat-model";
const TEST_REASONING_MODEL: &str = "test-reasoning-model";
const TEST_LOCAL_MODEL: &str = "test-local-model";

struct CapturedReq {
    method: String,
    path: String,
    body: Value,
}

async fn spawn_scripted_http(
    responses: Vec<(u16, &'static str, String)>,
) -> Result<(String, Arc<Mutex<Vec<CapturedReq>>>), Box<dyn std::error::Error>> {
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let captured: Arc<Mutex<Vec<CapturedReq>>> = Arc::new(Mutex::new(Vec::new()));
    let cap_clone = Arc::clone(&captured);
    tokio::spawn(async move {
        for (status, content_type, resp_body) in responses {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let req = read_http_request(&mut sock).await;
            if let Ok(mut guard) = cap_clone.lock() {
                guard.push(req);
            }
            let header = format!(
                "HTTP/1.1 {status} OK\r\nContent-Type: {content_type}\r\nContent-Length: {}\r\nConnection: close\r\n\r\n",
                resp_body.len()
            );
            if sock.write_all(header.as_bytes()).await.is_err()
                || sock.write_all(resp_body.as_bytes()).await.is_err()
                || sock.shutdown().await.is_err()
            {
                break;
            }
        }
    });
    Ok((format!("http://{addr}"), captured))
}

async fn read_http_request(sock: &mut tokio::net::TcpStream) -> CapturedReq {
    let mut buf = Vec::with_capacity(4096);
    let mut tmp = [0_u8; 4096];
    let mut header_end = None;
    let mut content_len = 0_usize;
    while let Ok(n) = sock.read(&mut tmp).await {
        if n == 0 {
            break;
        }
        buf.extend_from_slice(&tmp[..n]);
        if header_end.is_none()
            && let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n")
        {
            header_end = Some(pos + 4);
            for line in String::from_utf8_lossy(&buf[..pos]).lines() {
                if let Some((k, v)) = line.split_once(':')
                    && k.eq_ignore_ascii_case("content-length")
                {
                    content_len = v.trim().parse::<usize>().unwrap_or(0);
                }
            }
        }
        if let Some(end) = header_end
            && buf.len() >= end + content_len
        {
            break;
        }
    }
    let end = header_end.unwrap_or(buf.len());
    let head = String::from_utf8_lossy(&buf[..end]);
    let mut parts = head.lines().next().unwrap_or("").split_whitespace();
    CapturedReq {
        method: parts.next().unwrap_or("").to_owned(),
        path: parts.next().unwrap_or("").to_owned(),
        body: serde_json::from_slice(&buf[end..]).unwrap_or(Value::Null),
    }
}

fn sse_tool_then_text(dialect: ProviderDialect, tool_name: &str, args: &Value) -> Vec<String> {
    let args_str = args.to_string();
    match dialect {
        ProviderDialect::OpenAi => vec![
            format!(
                "event: response.created\ndata: {{\"type\":\"response.created\",\"response\":{{\"id\":\"resp_1\"}}}}\n\n\
                 event: response.output_item.done\ndata: {}\n\n\
                 event: response.completed\ndata: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"resp_1\",\"status\":\"completed\",\"usage\":{{\"input_tokens\":120,\"output_tokens\":20}}}}}}\n\n",
                json!({"type":"response.output_item.done","output_index":0,"item":{"type":"function_call","id":"fc_1","call_id":"call_1","name":tool_name,"arguments":args_str}})
            ),
            "event: response.created\ndata: {\"type\":\"response.created\",\"response\":{\"id\":\"resp_2\"}}\n\n\
             event: response.output_text.delta\ndata: {\"type\":\"response.output_text.delta\",\"delta\":\"All set.\"}\n\n\
             event: response.completed\ndata: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"status\":\"completed\",\"usage\":{\"input_tokens\":140,\"output_tokens\":5}}}\n\n".to_owned(),
        ],
        ProviderDialect::Anthropic => vec![
            format!(
                "event: message_start\ndata: {{\"type\":\"message_start\",\"message\":{{\"id\":\"msg_1\",\"usage\":{{\"input_tokens\":120,\"output_tokens\":0}}}}}}\n\n\
                 event: content_block_start\ndata: {}\n\n\
                 event: content_block_delta\ndata: {}\n\n\
                 event: content_block_stop\ndata: {{\"type\":\"content_block_stop\",\"index\":0}}\n\n\
                 event: message_delta\ndata: {{\"type\":\"message_delta\",\"delta\":{{\"stop_reason\":\"tool_use\"}},\"usage\":{{\"output_tokens\":20}}}}\n\n\
                 event: message_stop\ndata: {{\"type\":\"message_stop\"}}\n\n",
                json!({"type":"content_block_start","index":0,"content_block":{"type":"tool_use","id":"toolu_1","name":tool_name,"input":{}}}),
                json!({"type":"content_block_delta","index":0,"delta":{"type":"input_json_delta","partial_json":args_str}})
            ),
            "event: message_start\ndata: {\"type\":\"message_start\",\"message\":{\"id\":\"msg_2\",\"usage\":{\"input_tokens\":140,\"output_tokens\":0}}}\n\n\
             event: content_block_start\ndata: {\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"text\",\"text\":\"\"}}\n\n\
             event: content_block_delta\ndata: {\"type\":\"content_block_delta\",\"index\":0,\"delta\":{\"type\":\"text_delta\",\"text\":\"All set.\"}}\n\n\
             event: content_block_stop\ndata: {\"type\":\"content_block_stop\",\"index\":0}\n\n\
             event: message_delta\ndata: {\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":5}}\n\n\
             event: message_stop\ndata: {\"type\":\"message_stop\"}\n\n".to_owned(),
        ],
        ProviderDialect::GoogleGemini => vec![
            format!(
                "data: {}\n\n",
                json!({"candidates":[{"content":{"role":"model","parts":[{"functionCall":{"name":tool_name,"args":args}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":120,"candidatesTokenCount":20}})
            ),
            format!(
                "data: {}\n\n",
                json!({"candidates":[{"content":{"role":"model","parts":[{"text":"All set."}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":140,"candidatesTokenCount":5}})
            ),
        ],
        _ => Vec::new(),
    }
}

async fn setup_eval_engine(
    dir: &std::path::Path,
    dialect: ProviderDialect,
    base_url: &str,
    ctx_limit: u64,
) -> Result<Arc<InProcessEngine>, Box<dyn std::error::Error>> {
    let engine = InProcessEngine::open(dir, Some(VaultKey::generate()?))?;
    let provider = engine
        .create_provider(
            format!("eval-{dialect:?}"),
            dialect,
            format!("{base_url}/v1"),
            TEST_CHAT_MODEL.to_owned(),
            String::new(),
            String::new(),
            Some("sk-eval-key".to_owned()),
        )
        .await?;
    engine
        .save_settings(AppSettings {
            active_provider_id: provider.id.clone(),
            active_model_id: TEST_CHAT_MODEL.to_owned(),
            trust_preset: TrustPreset::UnchainedSandbox,
            wallet_daily_ceiling_micros: None,
            ..AppSettings::default()
        })
        .await?;
    engine
        .set_kv_meta(
            format!("provider.adv:{}", provider.id),
            json!({
                "allowInsecureHttp": true,
                "useStatefulChaining": false,
                "modelOverrides": { TEST_CHAT_MODEL: { "contextLimit": ctx_limit } }
            })
            .to_string(),
        )
        .await?;
    Ok(engine)
}

async fn wait_run_finish(
    rx: &mut tokio::sync::broadcast::Receiver<EngineEvent>,
    thread_id: &str,
) -> Result<(), Box<dyn std::error::Error>> {
    tokio::time::timeout(std::time::Duration::from_secs(15), async {
        while let Ok(ev) = rx.recv().await {
            if let EngineEvent::RunFinished { thread_id: tid, .. } = ev
                && tid == thread_id
            {
                break;
            }
        }
    })
    .await?;
    Ok(())
}

fn extract_prefix(body: &Value) -> Value {
    json!({
        "tools": body.get("tools"),
        "system": body
            .get("system")
            .or_else(|| body.get("systemInstruction"))
            .or_else(|| body.get("system_instruction"))
            .or_else(|| body.get("instructions")),
    })
}

fn node(id: &str, role: NodeRole, content: &str, meta: Option<Value>) -> NodeRecord {
    NodeRecord {
        id: id.to_owned(),
        thread_id: "t-eval".to_owned(),
        parent_id: None,
        role,
        content: content.to_owned(),
        provider_meta_json: meta.map(|v| v.to_string()),
        created_at_ms: 1,
    }
}

#[tokio::test]
async fn multi_step_prefix_stays_byte_identical_across_memory_save_and_skill_unload()
-> Result<(), Box<dyn std::error::Error>> {
    for dialect in [
        ProviderDialect::Anthropic,
        ProviderDialect::OpenAi,
        ProviderDialect::GoogleGemini,
    ] {
        let dir = tempdir()?;
        let workspace = dir.path().join("workspace");
        let skill_dir = workspace.join(".agents/skills/demo-skill");
        std::fs::create_dir_all(&skill_dir)?;
        std::fs::write(
            skill_dir.join("SKILL.md"),
            "---\nname: demo-skill\ndescription: Demo skill\n---\nInstructions.\n",
        )?;

        let frames = sse_tool_then_text(
            dialect,
            "memory_save",
            &json!({ "key": "mid_run_fact", "value": "prefer immutable prefixes", "scope": "global" }),
        );
        let (base_url, captured) = spawn_scripted_http(
            frames
                .into_iter()
                .map(|b| (200, "text/event-stream", b))
                .collect(),
        )
        .await?;
        let engine = setup_eval_engine(dir.path(), dialect, &base_url, 128_000).await?;
        engine
            .set_kv_meta(
                "agent.workspace_root".to_owned(),
                workspace.to_string_lossy().into_owned(),
            )
            .await?;

        let thread = engine
            .create_thread(None, "Prefix Eval".to_owned(), ThreadMode::Act, None, None)
            .await?;
        engine
            .set_kv_meta(
                format!("thread.unloaded_skills:{}", thread.id),
                json!(["demo-skill"]).to_string(),
            )
            .await?;

        let mut rx = engine.subscribe_events();
        engine
            .send_and_stream_reply(thread.id.clone(), None, "Save a note.".to_owned())
            .await?;
        wait_run_finish(&mut rx, &thread.id).await?;
        engine.shutdown().await?;

        let reqs = captured.lock().map_err(|_| "lock poisoned")?;
        assert_eq!(reqs.len(), 2, "{dialect:?}: expected 2 LLM steps");
        let p0 = serde_json::to_string(&extract_prefix(&reqs[0].body))?;
        let p1 = serde_json::to_string(&extract_prefix(&reqs[1].body))?;
        assert_eq!(
            p0, p1,
            "{dialect:?}: serialized tools/system prefix drifted mid-run"
        );
        let step1_body = reqs[1].body.to_string();
        assert!(step1_body.contains("mid_run_fact"));
        assert!(step1_body.contains("demo-skill"));
    }
    Ok(())
}

#[test]
fn replay_context_tools_hash_constant_and_opaque_reasoning_preserved() {
    let tools_step0 = wire_tools_with_deferred_mcp(ProviderDialect::Anthropic, 0);
    let tools_json = serde_json::to_string(&tools_step0).unwrap_or_default();
    let ctx0 = ReplayContext::new(
        ProviderDialect::Anthropic,
        "prov-1",
        TEST_REASONING_MODEL,
        "frozen system prompt",
        &tools_json,
        Some("t-1"),
    );
    let ctx1 = ReplayContext::new(
        ProviderDialect::Anthropic,
        "prov-1",
        TEST_REASONING_MODEL,
        "frozen system prompt",
        &tools_json,
        Some("t-1"),
    );
    assert_eq!(ctx0.tools_hash, ctx1.tools_hash);
    assert_eq!(ctx0.system_hash, ctx1.system_hash);

    let origin = TurnOriginMeta {
        dialect: ProviderDialect::Anthropic,
        provider_id: "prov-1".to_owned(),
        model_id: TEST_REASONING_MODEL.to_owned(),
        system_hash: ctx0.system_hash.clone(),
        tools_hash: ctx0.tools_hash.clone(),
    };
    assert!(can_replay_opaque_reasoning(Some(&origin), &ctx1, false));

    let drifted = ReplayContext::new(
        ProviderDialect::Anthropic,
        "prov-1",
        TEST_REASONING_MODEL,
        "frozen system prompt",
        "[]",
        Some("t-1"),
    );
    assert_ne!(ctx0.tools_hash, drifted.tools_hash);
    assert!(!can_replay_opaque_reasoning(Some(&origin), &drifted, false));
}

#[test]
fn anthropic_single_mcp_deferral_and_stable_context_management() {
    let anth_tools = wire_tools_with_deferred_mcp(ProviderDialect::Anthropic, 3);
    assert!(
        anth_tools.iter().any(
            |t| t.get("type").and_then(Value::as_str) == Some("tool_search_tool_bm25_20251119")
        )
    );
    assert!(!anth_tools.iter().any(|t| matches!(
        t.get("name").and_then(Value::as_str),
        Some("mcp_search" | "mcp_schema" | "mcp_call")
    )));
    let openai_tools = wire_tools_with_deferred_mcp(ProviderDialect::OpenAi, 3);
    assert!(
        openai_tools
            .iter()
            .any(|t| t.get("name").and_then(Value::as_str) == Some("mcp_search"))
    );

    let make_hist = |n: usize| -> Vec<NodeRecord> {
        (0..n)
            .map(|i| {
                let role = if i % 2 == 0 {
                    NodeRole::User
                } else {
                    NodeRole::Assistant
                };
                node(&format!("n{i}"), role, "hi", None)
            })
            .collect()
    };
    let short = make_hist(4);
    let long = make_hist(10);
    let req = |h: &[NodeRecord], compact: bool| {
        build_eval_request_body(
            ProviderDialect::Anthropic,
            TEST_CHAT_MODEL,
            "sys",
            h,
            Some(&anth_tools),
            None,
            false,
            compact,
            None,
        )
    };
    assert!(req(&short, false).get("context_management").is_none());
    assert!(req(&long, false).get("context_management").is_none());
    let on_short = req(&short, true);
    let on_long = req(&long, true);
    assert_eq!(
        on_short.get("context_management"),
        on_long.get("context_management")
    );
    assert!(on_short.get("context_management").is_some());
}

#[test]
fn gemini_chained_interactions_omit_system_instruction() {
    let history = vec![node("u1", NodeRole::User, "Hello", None)];
    let gem = |prev: Option<&str>, store: bool, cc: Option<&str>| {
        build_eval_request_body(
            ProviderDialect::GoogleGemini,
            TEST_CHAT_MODEL,
            "Pinned system instructions",
            &history,
            None,
            prev,
            store,
            false,
            cc,
        )
    };
    assert!(gem(None, true, None).get("system_instruction").is_some());
    let chained = gem(Some("inter_prev_1"), true, None);
    assert_eq!(
        chained
            .get("previous_interaction_id")
            .and_then(Value::as_str),
        Some("inter_prev_1")
    );
    assert!(chained.get("system_instruction").is_none());
    let cached_gc = gem(None, false, Some("cachedContents/abc123"));
    assert_eq!(
        cached_gc.get("cachedContent").and_then(Value::as_str),
        Some("cachedContents/abc123")
    );
    assert!(cached_gc.get("systemInstruction").is_none() && cached_gc.get("tools").is_none());
}

#[tokio::test]
async fn gemini_explicit_cache_lifecycle_and_fallback() -> Result<(), Box<dyn std::error::Error>> {
    let ok = json!({ "name": "cachedContents/abc123" }).to_string();
    let (base_url, captured) = spawn_scripted_http(vec![
        (200, "application/json", ok.clone()),
        (200, "application/json", ok),
        (200, "application/json", "{}".to_owned()),
        (
            400,
            "application/json",
            r#"{"error":"unsupported"}"#.to_owned(),
        ),
    ])
    .await?;
    let client = eval_http_client()?;
    let reg = gemini_cache::GeminiCacheRegistry::default();
    let keys = KeyRing::new(vec!["gk-test".to_owned().into()]);

    let ensure = |model, now_ms| {
        gemini_cache::ensure_cached_content(
            &reg,
            &client,
            &base_url,
            model,
            AuthMode::Native,
            &keys,
            "sys",
            &[],
            900,
            now_ms,
        )
    };
    let h1 = ensure(TEST_CHAT_MODEL, 1_000)
        .await
        .ok_or("expected handle")?;
    let h2 = ensure(TEST_CHAT_MODEL, 2_000)
        .await
        .ok_or("expected reused")?;
    assert_eq!(
        (h1.name.as_str(), h2.name.as_str()),
        ("cachedContents/abc123", "cachedContents/abc123")
    );

    let refreshed = gemini_cache::refresh_cached_content(
        &reg,
        &client,
        &base_url,
        AuthMode::Native,
        &keys,
        &h1,
        1_800,
        3_000,
    )
    .await
    .ok_or("expected refreshed handle")?;
    assert!(refreshed.expire_time_ms > h1.expire_time_ms);
    assert!(
        gemini_cache::delete_cached_content(
            &reg,
            &client,
            &base_url,
            AuthMode::Native,
            &keys,
            &refreshed
        )
        .await
    );
    assert!(ensure(TEST_LOCAL_MODEL, 4_000).await.is_none());
    assert!(reg.is_unsupported(&base_url, TEST_LOCAL_MODEL));

    let reqs = captured.lock().map_err(|_| "lock poisoned")?;
    assert_eq!(reqs.len(), 4);
    assert_eq!(
        (
            reqs[0].method.as_str(),
            reqs[1].method.as_str(),
            reqs[2].method.as_str()
        ),
        ("POST", "PATCH", "DELETE")
    );
    assert!(reqs[0].path.ends_with("/v1beta/cachedContents"));
    Ok(())
}

#[test]
fn sixteenth_unread_tool_stays_intact_and_model_rates_drive_cache_ratio() {
    let big = "x".repeat(4_000);
    let mut history = vec![node("u0", NodeRole::User, "Run 16 tools.", None)];
    for i in 1..=16 {
        history.push(node(
            &format!("a{i}"),
            NodeRole::Assistant,
            "",
            Some(json!({ "tool_calls": [{ "id": format!("c{i}"), "name": "fs_read", "arguments": "{}" }] })),
        ));
        history.push(node(
            &format!("t{i}"),
            NodeRole::Tool,
            &format!("result {i}: {big}"),
            Some(json!({ "tool_call_id": format!("c{i}"), "tool_name": "fs_read" })),
        ));
    }

    let policy = TurnToolCompactionPolicy {
        max_tool_chars: 1_200,
        ctx_window: Some(25_000),
        base_tokens: 1_000,
        cache_ratio_permille: 100,
        is_continuing: false,
        history_open_available: false,
    };
    let compacted = compact_tool_outputs_for_turn(&history, &policy);
    let last_tool = compacted
        .iter()
        .find(|n| n.id == "t16")
        .expect("t16 present");
    assert_eq!(
        last_tool.content.len(),
        history.last().expect("last").content.len()
    );

    history.push(node("a17", NodeRole::Assistant, "Reviewed t16.", None));
    let after_read = compact_tool_outputs_with_policy(&history, 1_200, 100, false, false);
    let t16_after = after_read
        .iter()
        .find(|n| n.id == "t16")
        .expect("t16 after read");
    assert!(t16_after.content.len() < big.len());

    assert_eq!(
        cache_ratio_from_rates(Some(3_000_000), Some(300_000), false),
        100
    );
    assert_eq!(
        cache_ratio_from_rates(Some(2_000_000), Some(1_000_000), false),
        500
    );
    assert_eq!(cache_ratio_from_rates(None, None, true), 1_000);
}

#[tokio::test]
async fn live_context_prune_fold_chains_tool_result_under_compaction_summary()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let frames = sse_tool_then_text(
        ProviderDialect::OpenAi,
        "context_prune",
        &json!({
            "action": "fold",
            "summary": "Folded prior conversation cleanly.",
            "keep_recent_tokens": 2_000
        }),
    );
    let (base_url, captured) = spawn_scripted_http(
        frames
            .into_iter()
            .map(|b| (200, "text/event-stream", b))
            .collect(),
    )
    .await?;
    let engine = setup_eval_engine(dir.path(), ProviderDialect::OpenAi, &base_url, 20_000).await?;

    let thread = engine
        .create_thread(None, "Fold Eval".to_owned(), ThreadMode::Act, None, None)
        .await?;
    let mut parent: Option<String> = None;
    for idx in 0..14 {
        let u = engine
            .append_node(
                thread.id.clone(),
                parent.clone(),
                NodeRole::User,
                format!("Old user turn {idx}: {}", "a".repeat(1_600)),
                None,
            )
            .await?;
        let a = engine
            .append_node(
                thread.id.clone(),
                Some(u.id),
                NodeRole::Assistant,
                format!("Old assistant turn {idx}: {}", "b".repeat(1_600)),
                None,
            )
            .await?;
        parent = Some(a.id);
    }

    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(
            thread.id.clone(),
            parent,
            "Please fold earlier context.".to_owned(),
        )
        .await?;
    wait_run_finish(&mut rx, &thread.id).await?;

    let nodes = engine.list_nodes(thread.id.clone()).await?;
    engine.shutdown().await?;

    let summary = nodes
        .iter()
        .find(|n| n.role == NodeRole::CompactionSummary)
        .ok_or("expected CompactionSummary node from context_prune(fold)")?;
    let tool_node = nodes
        .iter()
        .find(|n| n.role == NodeRole::Tool)
        .ok_or("expected Tool result node after context_prune(fold)")?;
    assert_eq!(tool_node.parent_id.as_deref(), Some(summary.id.as_str()));

    let reqs = captured.lock().map_err(|_| "lock poisoned")?;
    assert_eq!(reqs.len(), 2);
    assert!(
        reqs[1]
            .body
            .to_string()
            .contains("Folded prior conversation cleanly.")
    );
    Ok(())
}

#[test]
fn scaled_keep_recent_tokens_and_cache_accounting_without_double_counting() {
    assert_eq!(scaled_keep_recent_tokens(None), 15_000);
    assert_eq!(scaled_keep_recent_tokens(Some(8_000)), 2_000);
    assert_eq!(scaled_keep_recent_tokens(Some(200_000)), 25_000);
    assert_eq!(scaled_keep_recent_tokens(Some(1_000_000)), 64_000);

    let anth_usage = UsageMetrics {
        input_tokens: 1_000,
        cached_input_tokens: 4_000,
        cache_creation_input_tokens: 2_000,
        cache_creation_1h_input_tokens: 2_000,
        ..UsageMetrics::default()
    };
    assert_eq!(
        prompt_tokens_for_dialect(ProviderDialect::Anthropic, &anth_usage),
        7_000
    );

    let oai_usage = UsageMetrics {
        input_tokens: 10_000,
        cached_input_tokens: 8_000,
        ..UsageMetrics::default()
    };
    assert_eq!(
        prompt_tokens_for_dialect(ProviderDialect::OpenAi, &oai_usage),
        10_000
    );
    assert_eq!(
        prompt_tokens_for_dialect(ProviderDialect::GoogleGemini, &oai_usage),
        10_000
    );

    let mk = |id, meta| vec![node(id, NodeRole::Assistant, "ok", Some(meta))];
    let oai_hist = mk(
        "a1",
        json!({"origin":{"dialect":"openai"},"usage":{"input_tokens":10_000,"cached_input_tokens":8_000}}),
    );
    let gem_hist = mk(
        "a2",
        json!({"origin":{"dialect":"google_gemini"},"usage":{"input_tokens":10_000,"cached_input_tokens":5_000}}),
    );
    let anth_hist = mk(
        "a3",
        json!({"origin":{"dialect":"anthropic"},"usage":{"input_tokens":1_000,"cached_input_tokens":7_000,"cache_creation_input_tokens":2_000,"cache_creation_1h_input_tokens":2_000}}),
    );
    assert_eq!(latest_prompt_cache_hit_pct(&oai_hist), Some(80));
    assert_eq!(latest_prompt_cache_hit_pct(&gem_hist), Some(50));
    assert_eq!(latest_prompt_cache_hit_pct(&anth_hist), Some(70));
}
