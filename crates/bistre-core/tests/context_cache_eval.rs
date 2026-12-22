//! Deterministic multi-step replay evaluation suite for immutable prompt prefixes
//! and live `context_prune(fold)` DAG chaining.

use std::io::Write;
use std::sync::{Arc, Mutex};

use bistre_core::{InProcessEngine, VaultKey};
use bistre_protocol::{
    AppSettings, EngineEvent, NodeRole, ProviderDialect, ThreadMode, TrustPreset, lock_or_recover,
};
use serde_json::{Value, json};
use tempfile::tempdir;
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;

const TEST_CHAT_MODEL: &str = "test-chat-model";

struct CapturedReq {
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
            lock_or_recover(&cap_clone, "context_cache_eval_captured").push(req);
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
        if let Some(chunk) = tmp.get(..n) {
            buf.extend_from_slice(chunk);
        }
        if header_end.is_none()
            && let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n")
        {
            header_end = Some(pos + 4);
            if let Some(head_bytes) = buf.get(..pos) {
                for line in String::from_utf8_lossy(head_bytes).lines() {
                    if let Some((k, v)) = line.split_once(':')
                        && k.eq_ignore_ascii_case("content-length")
                    {
                        content_len = v.trim().parse::<usize>().unwrap_or(0);
                    }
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
    let body = match buf.get(end..).map(serde_json::from_slice) {
        Some(Ok(v)) => v,
        Some(Err(_)) | None => Value::Null,
    };
    CapturedReq { body }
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
        ProviderDialect::CustomOpenAi => Vec::new(),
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
        let mut skill_file = std::fs::File::create(skill_dir.join("SKILL.md"))?;
        skill_file
            .write_all(b"---\nname: demo-skill\ndescription: Demo skill\n---\nInstructions.\n")?;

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

        let reqs = lock_or_recover(&captured, "context_cache_eval_read");
        assert_eq!(reqs.len(), 2, "{dialect:?}: expected 2 LLM steps");
        let [first, second] = reqs.as_slice() else {
            return Err("expected 2 captured requests".into());
        };
        let p0 = serde_json::to_string(&extract_prefix(&first.body))?;
        let p1 = serde_json::to_string(&extract_prefix(&second.body))?;
        assert_eq!(
            p0, p1,
            "{dialect:?}: serialized tools/system prefix drifted mid-run"
        );
        let step1_body = second.body.to_string();
        assert!(step1_body.contains("mid_run_fact"));
        assert!(step1_body.contains("demo-skill"));
    }
    Ok(())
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

    let reqs = lock_or_recover(&captured, "context_cache_eval_read_fold");
    let [_, second] = reqs.as_slice() else {
        return Err("expected 2 captured requests".into());
    };
    assert!(
        second
            .body
            .to_string()
            .contains("Folded prior conversation cleanly.")
    );
    Ok(())
}
