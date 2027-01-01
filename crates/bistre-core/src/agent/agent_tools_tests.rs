use super::*;
use crate::tool_spill::spill_off_worker;
use bistre_protocol::{EngineEvent, NodeRole, ToolApprovalDecision, ToolRiskTier};
use serde_json::json;
use std::sync::Arc;
use std::time::{Duration, Instant};
use tempfile::tempdir;

#[test]
fn mcp_schema_deferral_activates_past_six_tools() -> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("t.sqlite"))?;
    let srv = McpServerConfig {
        id: "srv1".to_owned(),
        name: "Demo".to_owned(),
        transport: "http".to_owned(),
        command: String::new(),
        args: Vec::new(),
        url: "http://127.0.0.1:9999".to_owned(),
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    };
    storage.set_kv_meta(
        "agent.mcp_servers".to_owned(),
        serde_json::to_string(&vec![srv])?,
    )?;
    let defs: Vec<McpDiscoveredTool> = (0..9)
        .map(|i| McpDiscoveredTool {
            server_id: "srv1".to_owned(),
            name: format!("tool_{i:02}"),
            description: format!("Desc {i}"),
            input_schema: json!({"type": "object", "properties": {}}),
            cache_ttl_ms: None,
            cache_private: false,
        })
        .collect();
    storage.set_kv_meta(
        "mcp.tools_cache:srv1".to_owned(),
        serde_json::to_string(&defs)?,
    )?;

    let catalog = resolve_active_tool_catalog(&storage, None, ThreadMode::Act)?;
    assert_eq!(catalog.deferred_mcp_schemas.len(), 3);
    assert!(
        catalog
            .canonical_schemas
            .iter()
            .any(|s| s.name.as_ref() == "mcp_search")
    );
    assert!(
        catalog
            .canonical_schemas
            .iter()
            .any(|s| s.name.as_ref() == "mcp_schema")
    );
    assert!(
        catalog
            .canonical_schemas
            .iter()
            .any(|s| s.name.as_ref() == "mcp_call")
    );
    // 6 direct MCP tools + `mcp_search` + `mcp_schema` + `mcp_call` + `todo` = 10 schemas.
    assert!(
        catalog
            .canonical_schemas
            .iter()
            .any(|s| s.name.as_ref() == "todo")
    );
    assert_eq!(catalog.canonical_schemas.len(), 10);
    Ok(())
}

fn test_http_mcp(id: &str, name: &str, url: String) -> McpServerConfig {
    McpServerConfig {
        id: id.to_owned(),
        name: name.to_owned(),
        transport: "http".to_owned(),
        command: String::new(),
        args: Vec::new(),
        url,
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    }
}

#[tokio::test]
async fn mcp_call_dispatches_deferred_tool_without_mutating_canonical()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::test_support::{MockServer, Scripted};

    let mock = MockServer::start(vec![
        Scripted::json(
            200,
            &json!({"jsonrpc":"2.0","id":1,"result":{"resultType":"complete","supportedVersions":["2026-07-28"],"capabilities":{"tools":{}}}}),
        ),
        Scripted::json(
            200,
            &json!({"jsonrpc":"2.0","id":3,"result":{"isError":false,"content":[{"type":"text","text":"ok-by-wire"}]}}),
        ),
        Scripted::json(
            200,
            &json!({"jsonrpc":"2.0","id":3,"result":{"isError":false,"content":[{"type":"text","text":"ok-by-pair"}]}}),
        ),
    ])
    .await?;
    let dir = tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let srv = test_http_mcp("srv-defer", "Deferred", format!("{}/mcp", mock.base()));
    engine
        .set_kv_meta(
            "agent.mcp_servers".to_owned(),
            serde_json::to_string(&vec![srv])?,
        )
        .await?;
    let defs: Vec<McpDiscoveredTool> = (0..9)
        .map(|i| McpDiscoveredTool {
            server_id: "srv-defer".to_owned(),
            name: format!("tool_{i:02}"),
            description: format!("Desc {i}"),
            input_schema: json!({"type": "object", "properties": {"q": {"type": "string"}}}),
            cache_ttl_ms: None,
            cache_private: false,
        })
        .collect();
    engine
        .set_kv_meta(
            "mcp.tools_cache:srv-defer".to_owned(),
            serde_json::to_string(&defs)?,
        )
        .await?;

    let mut catalog = resolve_active_tool_catalog(&engine.storage, None, ThreadMode::Act)?;
    let before = catalog.canonical_json();
    let exposed_08 = crate::mcp::sanitize::exposed_mcp_tool_name("srv-defer", "tool_08");
    assert!(catalog.deferred_mcp_schemas.contains_key(&exposed_08));
    assert_eq!(permission_key("mcp_call"), "mcp");

    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        "t1",
        "r1",
        "turn:mcp-defer".to_owned(),
        services.now_unix_ms(),
    )?);
    let cancel = crate::mcp::mcp_cancel::CancellationToken::new();
    let run = |name, args| {
        dispatch_single_tool(
            &engine.storage,
            &services,
            &catalog,
            "t1",
            "r1",
            None,
            name,
            args,
            None,
            &cancel,
        )
    };
    let inspect_args = json!({ "tool_name": exposed_08 });
    let inspected = run("mcp_schema", &inspect_args).await?;
    assert!(inspected.ok && inspected.output_text.contains("\"q\""));
    let wire_args = json!({ "tool": exposed_08, "arguments": { "q": "a" } });
    let by_wire = run("mcp_call", &wire_args).await?;
    assert!(by_wire.ok && by_wire.output_text.contains("ok-by-wire"));
    let pair_args =
        json!({ "server_id": "srv-defer", "tool_name": "tool_08", "arguments": { "q": "b" } });
    let by_pair = run("mcp_call", &pair_args).await?;
    assert!(by_pair.ok && by_pair.output_text.contains("ok-by-pair"));
    assert_eq!(catalog.canonical_json(), before);
    let bad_args = json!({ "tool": exposed_08, "arguments": "bad" });
    let bad = run("mcp_call", &bad_args).await;
    assert_eq!(
        bad.err().and_then(|e| e.detail_code).as_deref(),
        Some("mcp_call_arguments_must_be_object")
    );
    drop(mock.finish().await);
    Ok(())
}

#[test]
fn mcp_catalog_sanitizes_input_schema_avoids_uuidv7_id_collisions()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("t.sqlite"))?;
    let id_a = "mcp_0195a1b2c3d470008000111111111111";
    let id_b = "mcp_0195a1b2c3d470008000222222222222";
    let servers = vec![
        test_http_mcp(id_a, "A", "http://127.0.0.1:9001".to_owned()),
        test_http_mcp(id_b, "B", "http://127.0.0.1:9002".to_owned()),
    ];
    storage.set_kv_meta(
        "agent.mcp_servers".to_owned(),
        serde_json::to_string(&servers)?,
    )?;
    let long_tool = "very_long_shared_mcp_tool_name_past_thirty_six_chars";
    let dirty = json!({
        "$schema": "https://json-schema.org/draft/2020-12/schema",
        "$defs": { "unused": { "type": "string" } },
        "type": "object",
        "properties": { "query": { "type": "string", "$id": "drop-me" } },
        "patternProperties": { "^x-": { "type": "string" } }
    });
    for sid in [id_a, id_b] {
        let defs = vec![McpDiscoveredTool {
            server_id: sid.to_owned(),
            name: long_tool.to_owned(),
            description: "Shared tool".to_owned(),
            input_schema: dirty.clone(),
            cache_ttl_ms: None,
            cache_private: false,
        }];
        storage.set_kv_meta(
            format!("mcp.tools_cache:{sid}"),
            serde_json::to_string(&defs)?,
        )?;
    }

    let catalog = resolve_active_tool_catalog(&storage, None, ThreadMode::Act)?;
    assert_eq!(catalog.mcp_dispatch.len(), 2);
    let mcp_schemas: Vec<&WireFunctionDef> = catalog
        .canonical_schemas
        .iter()
        .filter(|s| s.name.starts_with("mcp__"))
        .collect();
    assert_eq!(mcp_schemas.len(), 2);
    for schema in mcp_schemas {
        let name = schema.name.as_ref();
        assert!(name.starts_with("mcp__") && name.len() <= 64, "{name}");
        let params: Value = serde_json::from_str(schema.parameters.as_str())?;
        assert_eq!(params.get("type").and_then(Value::as_str), Some("object"));
        assert!(params.get("$schema").is_none() && params.get("$defs").is_none());
        assert!(params.get("patternProperties").is_none());
        assert!(params.pointer("/properties/query/$id").is_none());
        assert_eq!(
            params
                .pointer("/properties/query/type")
                .and_then(Value::as_str),
            Some("string")
        );
    }
    Ok(())
}

#[test]
fn wire_tool_formatting_matches_all_four_dialects() -> Result<(), serde_json::Error> {
    let cat = ActiveToolCatalog {
        canonical_schemas: vec![WireFunctionDef::new(
            "read",
            "Read a file",
            WireSchema::from_value(&json!({
                "type": "object",
                "properties": { "path": { "type": "string" } }
            })),
        )],
        ..ActiveToolCatalog::default()
    };
    let oai = cat.wire_tools_for_dialect(ProviderDialect::OpenAi);
    assert_eq!(oai.first().map(WireTool::name), Some("read"));
    let oai_json = serde_json::to_value(oai.first().ok_or_else(|| {
        serde_json::Error::io(std::io::Error::other("missing openai wire tool"))
    })?)?;
    assert_eq!(oai_json.get("type"), Some(&json!("function")));
    assert_eq!(oai_json.get("name"), Some(&json!("read")));

    let anth = cat.wire_tools_for_dialect(ProviderDialect::Anthropic);
    let anth_json = serde_json::to_value(anth.first().ok_or_else(|| {
        serde_json::Error::io(std::io::Error::other("missing anthropic wire tool"))
    })?)?;
    assert!(anth_json.get("input_schema").is_some());

    let gem = cat.wire_tools_for_dialect(ProviderDialect::GoogleGemini);
    let gem_json = serde_json::to_value(gem.first().ok_or_else(|| {
        serde_json::Error::io(std::io::Error::other("missing gemini wire tool"))
    })?)?;
    assert_eq!(gem_json.get("type"), Some(&json!("function")));

    let custom = cat.wire_tools_for_dialect(ProviderDialect::CustomOpenAi);
    let custom_json = serde_json::to_value(custom.first().ok_or_else(|| {
        serde_json::Error::io(std::io::Error::other("missing custom wire tool"))
    })?)?;
    assert_eq!(
        custom_json.get("function").and_then(|f| f.get("name")),
        Some(&json!("read"))
    );
    Ok(())
}

#[tokio::test]
async fn end_to_end_agentic_tool_loop_reads_file_handles_approval_deny()
-> Result<(), Box<dyn std::error::Error>> {
    use std::sync::atomic::{AtomicUsize, Ordering as AtomicOrd};
    use tokio::io::{AsyncReadExt, AsyncWriteExt};
    use tokio::net::TcpListener;

    let dir = tempdir()?;
    let ws = dir.path().join("workspace");
    std::fs::create_dir_all(&ws)?;
    bistre_protocol::atomic_write_bytes(&ws.join("note.txt"), b"hello agent tool loop\n")?;

    let turn_counter = Arc::new(AtomicUsize::new(0));
    let counter_clone = Arc::clone(&turn_counter);
    let listener = TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;

    let server = crate::task_spawn::spawn_erased(async move {
        for _ in 0..4 {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            let mut req_buf = Vec::with_capacity(8192);
            let mut chunk = [0_u8; 8192];
            let mut header_end: Option<usize> = None;
            let mut declared_len: usize = 0;
            while let Ok(n) = sock.read(&mut chunk).await {
                if n == 0 {
                    break;
                }
                req_buf.extend_from_slice(chunk.get(..n).unwrap_or_default());
                if header_end.is_none()
                    && let Some(pos) = req_buf.windows(4).position(|w| w == b"\r\n\r\n")
                {
                    header_end = Some(pos + 4);
                    let head = String::from_utf8_lossy(req_buf.get(..pos).unwrap_or_default());
                    declared_len = head
                        .lines()
                        .filter_map(|l| l.split_once(':'))
                        .find(|(k, _)| k.trim().eq_ignore_ascii_case("content-length"))
                        .and_then(|(_, v)| match v.trim().parse::<usize>() {
                            Ok(len) => Some(len),
                            Err(_) => None,
                        })
                        .unwrap_or(0);
                }
                if let Some(body_start) = header_end
                    && req_buf.len().saturating_sub(body_start) >= declared_len
                {
                    break;
                }
            }
            let req_text = String::from_utf8_lossy(&req_buf).into_owned();
            let step = counter_clone.fetch_add(1, AtomicOrd::SeqCst);
            let body = match step {
                0 => concat!(
                    "data: {\"type\":\"response.output_item.added\",\"item\":{\"id\":\"fc_1\",\"type\":\"function_call\",\"call_id\":\"call_read_1\",\"name\":\"read\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\"}\"}}\n\n",
                    "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_1\",\"usage\":{\"input_tokens\":10,\"output_tokens\":5}}}\n\n",
                )
                .to_owned(),
                1 => {
                    assert!(
                        req_text.contains("hello agent tool loop"),
                        "Turn 2 wire payload must include paired tool_result output: {req_text}"
                    );
                    concat!(
                        "data: {\"type\":\"response.output_item.added\",\"item\":{\"id\":\"fc_2\",\"type\":\"function_call\",\"call_id\":\"call_edit_2\",\"name\":\"edit\",\"arguments\":\"{\\\"path\\\":\\\"note.txt\\\",\\\"target\\\":\\\"hello\\\",\\\"replacement\\\":\\\"hi\\\"}\"}}\n\n",
                        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_2\",\"usage\":{\"input_tokens\":20,\"output_tokens\":6}}}\n\n",
                    )
                    .to_owned()
                }
                _ => {
                    assert!(
                        req_text.contains("denied by user"),
                        "Turn 3 wire payload must include synthetic denied tool_result: {req_text}"
                    );
                    concat!(
                        "data: {\"type\":\"response.output_text.delta\",\"delta\":\"Understood, I did not edit note.txt.\"}\n\n",
                        "data: {\"type\":\"response.completed\",\"response\":{\"id\":\"resp_3\",\"usage\":{\"input_tokens\":30,\"output_tokens\":10}}}\n\n",
                    )
                    .to_owned()
                }
            };
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                body.len(),
                body
            );
            if sock.write_all(resp.as_bytes()).await.is_err() {
                break;
            }
        }
    });

    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    engine
        .set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws.to_string_lossy().into_owned(),
        )
        .await?;
    let provider = engine
        .create_provider(
            "Mock OpenAI".to_owned(),
            ProviderDialect::OpenAi,
            format!("http://{addr}"),
            "gpt-test".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("sk-test-key".to_owned()),
        )
        .await?;
    let thread = engine
        .create_thread(None, "Tool Loop".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            bistre_protocol::ThreadPatch {
                provider_id_override: Some(Some(provider.id.clone())),
                model_id_override: Some(Some("gpt-test".to_owned())),
                ..bistre_protocol::ThreadPatch::default()
            },
        )
        .await?;

    let mut rx = engine.subscribe_events();
    let _user_node = engine
        .send_and_stream_reply(
            thread.id.clone(),
            None,
            "Read note.txt then edit it".to_owned(),
        )
        .await?;

    let mut saw_approval_req = false;
    let mut saw_final_reply = false;
    let deadline = Instant::now() + Duration::from_secs(10);
    while Instant::now() < deadline {
        match tokio::time::timeout(Duration::from_millis(200), rx.recv()).await {
            Ok(Ok(EngineEvent::ToolApprovalRequested {
                thread_id,
                run_id,
                call_id,
                tool_name,
                ..
            })) => {
                assert_eq!(tool_name, "edit");
                saw_approval_req = true;
                let delivered = engine
                    .respond_tool_approval(
                        thread_id,
                        run_id,
                        call_id,
                        bistre_protocol::ToolApprovalResponse::from(ToolApprovalDecision::Deny),
                    )
                    .await?;
                assert!(delivered);
            }
            Ok(Ok(EngineEvent::NodeCommitted { node })) => {
                if node.role == NodeRole::Assistant
                    && node
                        .content
                        .contains("Understood, I did not edit note.txt.")
                {
                    saw_final_reply = true;
                }
            }
            Ok(Ok(EngineEvent::RunFinished { .. })) => break,
            _ => {}
        }
    }
    assert!(saw_approval_req, "Tier-1 edit must pause for approval");
    assert!(saw_final_reply, "Loop must complete cleanly after denial");
    assert_eq!(
        bistre_protocol::read_bounded_to_string(&ws.join("note.txt"), 16 * 1024 * 1024)?,
        "hello agent tool loop\n"
    );
    server.abort();
    Ok(())
}

/// A large tool output is saved whole (atomic temp file + rename, no temp file left
/// behind) and the preview names the saved blob.
#[tokio::test]
async fn a_large_tool_output_is_saved_whole_without_leftover_temp_files()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let text = "x".repeat(TOOL_OUTPUT_SPILL_BYTES + 1);
    let preview = spill_off_worker(dir.path(), "t1", "call_1", &text).await;
    let head: String = preview.chars().take(160).collect();
    assert!(preview.contains("read(path=\"blob:"), "{head}");
    let entries: Vec<_> = std::fs::read_dir(dir.path().join("tool_blobs"))?
        .map(|e| e.map(|e| e.file_name().to_string_lossy().into_owned()))
        .collect::<Result<_, _>>()?;
    let [entry] = entries.as_slice() else {
        return Err(format!("one blob and no temp file: {entries:?}").into());
    };
    let saved = bistre_protocol::read_bounded_to_string(
        &dir.path().join("tool_blobs").join(entry),
        16 * 1024 * 1024,
    )?;
    assert_eq!(saved.len(), text.len());
    // Same thread can read its spilled blob; another thread is refused fail-closed.
    let read_ok = crate::tool_spill::read_thread_blob(dir.path(), "t1", entry, Some(1), Some(5))?;
    assert!(read_ok.ok);
    assert!(crate::tool_spill::read_thread_blob(dir.path(), "t2", entry, None, None).is_err());
    Ok(())
}

fn test_mcp_tool(server_id: &str, name: &str) -> McpDiscoveredTool {
    McpDiscoveredTool {
        server_id: server_id.to_owned(),
        name: name.to_owned(),
        description: format!("Desc {name}"),
        input_schema: json!({"type": "object", "properties": {"id": {"type": "string"}}}),
        cache_ttl_ms: None,
        cache_private: false,
    }
}

#[test]
fn mcp_three_tier_permission_precedence_zero_token_breakdown()
-> Result<(), Box<dyn std::error::Error>> {
    use crate::context_breakdown::{ContextCategoryKind, branch_context_breakdown};
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("t.sqlite"))?;
    let servers = vec![
        test_http_mcp("srv_a", "GitHub", "http://127.0.0.1:9001".to_owned()),
        test_http_mcp("srv_b", "Slack", "http://127.0.0.1:9002".to_owned()),
    ];
    storage.set_kv_meta(
        "agent.mcp_servers".to_owned(),
        serde_json::to_string(&servers)?,
    )?;
    storage.set_kv_meta(
        "mcp.tools_cache:srv_a".to_owned(),
        serde_json::to_string(&vec![
            test_mcp_tool("srv_a", "read_issue"),
            test_mcp_tool("srv_a", "create_issue"),
        ])?,
    )?;
    storage.set_kv_meta(
        "mcp.tools_cache:srv_b".to_owned(),
        serde_json::to_string(&vec![test_mcp_tool("srv_b", "post_message")])?,
    )?;
    let thread = storage.create_thread(None, "t", ThreadMode::Act, None, None)?;
    let user = storage.append_node(
        thread.id.clone(),
        None,
        NodeRole::User,
        "hi".to_owned(),
        None,
    )?;
    let before_mcp = branch_context_breakdown(&storage, None, &thread.id, &user.id, "", &|_| None)?
        .tokens_of(ContextCategoryKind::McpTools);

    storage.set_kv_meta(
        "agent.tool_permissions".to_owned(),
        json!({
            "mcp": "off",
            "mcp_server:srv_a": "ask",
            "mcp_tool:srv_a:create_issue": "off",
            "mcp_tool:srv_b:post_message": "allow",
        })
        .to_string(),
    )?;
    let catalog = resolve_active_tool_catalog(&storage, None, ThreadMode::Act)?;
    let read_w = crate::mcp::sanitize::exposed_mcp_tool_name("srv_a", "read_issue");
    let create_w = crate::mcp::sanitize::exposed_mcp_tool_name("srv_a", "create_issue");
    let post_w = crate::mcp::sanitize::exposed_mcp_tool_name("srv_b", "post_message");
    assert!(
        catalog.mcp_dispatch.contains_key(&read_w) && !catalog.mcp_dispatch.contains_key(&create_w)
    );
    assert!(catalog.mcp_dispatch.contains_key(&post_w));
    assert_eq!(
        resolve_mcp_tool_permission(&catalog.permissions, "srv_a", "read_issue", &read_w),
        Some(ToolPermission::Ask)
    );
    assert_eq!(
        resolve_mcp_tool_permission(&catalog.permissions, "srv_a", "create_issue", &create_w),
        Some(ToolPermission::Off)
    );
    assert_eq!(
        resolve_mcp_tool_permission(&catalog.permissions, "srv_b", "post_message", &post_w),
        Some(ToolPermission::Allow)
    );

    let after = branch_context_breakdown(&storage, None, &thread.id, &user.id, "", &|_| None)?;
    assert!(after.tokens_of(ContextCategoryKind::McpTools) < before_mcp);
    let disabled = after
        .mcp
        .iter()
        .flat_map(|s| &s.tools)
        .find(|t| t.name == "create_issue")
        .ok_or("missing create_issue")?;
    assert!(disabled.disabled && disabled.tokens == 0);
    Ok(())
}

#[tokio::test]
async fn deferred_mcp_call_enforces_three_tier_permissions_invalidates()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let srv = test_http_mcp("srv-defer", "Deferred", "http://127.0.0.1:9999".to_owned());
    engine
        .set_kv_meta(
            "agent.mcp_servers".to_owned(),
            serde_json::to_string(&vec![srv])?,
        )
        .await?;
    let defs: Vec<McpDiscoveredTool> = (0..9)
        .map(|i| test_mcp_tool("srv-defer", &format!("tool_{i:02}")))
        .collect();
    engine
        .set_kv_meta(
            "mcp.tools_cache:srv-defer".to_owned(),
            serde_json::to_string(&defs)?,
        )
        .await?;
    engine
        .set_kv_meta(
            "agent.tool_permissions".to_owned(),
            json!({ "mcp": "ask", "mcp_server:srv-defer": "ask", "mcp_tool:srv-defer:tool_07": "allow", "mcp_tool:srv-defer:tool_08": "off" }).to_string(),
        )
        .await?;

    let catalog = resolve_active_tool_catalog(&engine.storage, None, ThreadMode::Act)?;
    let exp_07 = crate::mcp::sanitize::exposed_mcp_tool_name("srv-defer", "tool_07");
    let exp_08 = crate::mcp::sanitize::exposed_mcp_tool_name("srv-defer", "tool_08");
    assert!(
        catalog.deferred_mcp_schemas.contains_key(&exp_07)
            && !catalog.deferred_mcp_schemas.contains_key(&exp_08)
    );
    let wire_07 = json!({ "tool": exp_07, "arguments": {} });
    let pair_07 = json!({ "server_id": "srv-defer", "tool_name": "tool_07", "arguments": {} });
    let pair_08 = json!({ "server_id": "srv-defer", "tool_name": "tool_08", "arguments": {} });
    assert_eq!(
        crate::mcp::agent_dispatch::resolve_call_permission(&catalog, "mcp_call", &wire_07),
        Some(ToolPermission::Allow)
    );
    assert_eq!(
        crate::mcp::agent_dispatch::resolve_call_permission(&catalog, "mcp_call", &pair_07),
        Some(ToolPermission::Allow)
    );
    assert_eq!(
        crate::mcp::agent_dispatch::resolve_call_permission(&catalog, "mcp_call", &pair_08),
        Some(ToolPermission::Off)
    );

    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    let permit = services.broker.issue("t1", "mcp_call", &wire_07);
    engine
        .set_kv_meta(
            "agent.tool_permissions".to_owned(),
            json!({ "mcp_server:srv-defer": "off" }).to_string(),
        )
        .await?;
    assert!(
        services
            .broker
            .claim(&permit, "t1", "mcp_call", &wire_07)
            .is_err()
    );

    let mut stale = catalog.clone();
    stale.permissions.insert(
        crate::mcp::agent_dispatch::mcp_server_permission_key("srv-defer"),
        ToolPermission::Off,
    );
    stale
        .permissions
        .remove(&crate::mcp::agent_dispatch::mcp_tool_permission_key(
            "srv-defer",
            "tool_07",
        ));
    let cancel = crate::mcp::mcp_cancel::CancellationToken::new();
    let blocked =
        crate::mcp::agent_dispatch::dispatch_mcp_call(&services, &stale, &wire_07, &cancel).await;
    assert_eq!(
        blocked.err().and_then(|e| e.detail_code).as_deref(),
        Some("mcp_tool_disabled")
    );
    Ok(())
}

#[test]
fn speculative_edit_compound_policy_advertised_schema_gate_fail()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("policy.sqlite3"))?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    let broker = crate::agent::approval::ToolApprovalBroker::try_new()?;
    let now_ms = 1_700_000_000_000;
    let edit_args = json!({
        "operations": [{"op": "edit", "path": "a.txt", "target": "a", "replacement": "b"}],
        "verify": [{"command": "cargo check"}]
    });

    // Hidden speculative_edit (not in canonical_schemas) is blocked even when shell=Allow.
    let mut hidden_cat = ActiveToolCatalog {
        canonical_schemas: vec![
            WireFunctionDef::new("shell", "", WireSchema::default_object()),
            WireFunctionDef::new("edit", "", WireSchema::default_object()),
        ],
        trust_preset: TrustPreset::GuidedCraft,
        workspace_root: Some(ws.clone()),
        workspace_roots: vec![ws.clone()],
        permissions: HashMap::from([
            ("shell".to_owned(), ToolPermission::Allow),
            ("edit".to_owned(), ToolPermission::Allow),
        ]),
        ..ActiveToolCatalog::default()
    };
    hidden_cat.capability_token = Some(broker.mint_turn_capability(
        &storage,
        &hidden_cat,
        "t1",
        "r1",
        "turn:1".to_owned(),
        now_ms,
    )?);
    assert!(
        broker
            .verify_tool_capability(
                &hidden_cat,
                "t1",
                "r1",
                "speculative_edit",
                ToolRiskTier::Tier2ExternalSideEffect,
                &edit_args,
                now_ms + 100
            )
            .is_err()
    );

    // edit=Off blocks speculative_edit even when speculative_edit=Allow, shell=Allow, and advertised.
    let mut edit_off_cat = ActiveToolCatalog {
        canonical_schemas: vec![crate::tools::speculative_edit::speculative_edit_schema()],
        trust_preset: TrustPreset::GuidedCraft,
        workspace_root: Some(ws.clone()),
        workspace_roots: vec![ws],
        permissions: HashMap::from([
            ("speculative_edit".to_owned(), ToolPermission::Allow),
            ("shell".to_owned(), ToolPermission::Allow),
            ("edit".to_owned(), ToolPermission::Off),
        ]),
        ..ActiveToolCatalog::default()
    };
    assert_eq!(
        crate::mcp::agent_dispatch::resolve_call_permission(
            &edit_off_cat,
            "speculative_edit",
            &edit_args
        ),
        Some(ToolPermission::Off)
    );
    edit_off_cat.capability_token = Some(broker.mint_turn_capability(
        &storage,
        &edit_off_cat,
        "t1",
        "r1",
        "turn:2".to_owned(),
        now_ms,
    )?);
    assert!(
        broker
            .verify_tool_capability(
                &edit_off_cat,
                "t1",
                "r1",
                "speculative_edit",
                ToolRiskTier::Tier2ExternalSideEffect,
                &edit_args,
                now_ms + 100
            )
            .is_err()
    );
    assert_eq!(permission_key("speculative_edit"), "speculative_edit");
    Ok(())
}

#[test]
fn speculative_edit_prompts_on_ask_interpreter_verify_delete_ops()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open(dir.path().join("approve.sqlite3"))?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    let t2 = ToolRiskTier::Tier2ExternalSideEffect;
    let direct_args = json!({
        "operations": [{"op": "edit", "path": "a.txt", "target": "a", "replacement": "b"}],
        "verify": [{"command": "cargo check"}]
    });
    let piped_args = json!({
        "operations": [{"op": "edit", "path": "a.txt", "target": "a", "replacement": "b"}],
        "verify": [{"command": "cargo check | tee out.log"}]
    });
    let delete_args = json!({
        "operations": [{"op": "delete", "path": "a.txt"}],
        "verify": [{"command": "cargo check"}]
    });

    // speculative_edit=Ask with shell=Allow and edit=Allow resolves to Ask (does not auto-approve).
    let ask_cat = ActiveToolCatalog {
        permissions: HashMap::from([
            ("speculative_edit".to_owned(), ToolPermission::Ask),
            ("edit".to_owned(), ToolPermission::Allow),
            ("shell".to_owned(), ToolPermission::Allow),
        ]),
        ..ActiveToolCatalog::default()
    };
    let ask_perm = crate::mcp::agent_dispatch::resolve_call_permission(
        &ask_cat,
        "speculative_edit",
        &direct_args,
    );
    assert_eq!(ask_perm, Some(ToolPermission::Ask));
    let direct_json = direct_args.to_string();
    let piped_json = piped_args.to_string();
    let delete_json = delete_args.to_string();
    let ask_ctx = crate::agent::shell_prefix_allowlist::resolve_shell_approval_context(
        &storage,
        "speculative_edit",
        t2,
        &direct_json,
        Some(&ws),
        TrustPreset::GuidedCraft,
        ask_perm,
        always_asks("speculative_edit", &direct_args),
        false,
    );
    assert!(!ask_ctx.auto_approve);

    // Piped verify command requires interpreter and prompts under GuidedCraft even when all Allow.
    let piped_ctx = crate::agent::shell_prefix_allowlist::resolve_shell_approval_context(
        &storage,
        "speculative_edit",
        t2,
        &piped_json,
        Some(&ws),
        TrustPreset::GuidedCraft,
        Some(ToolPermission::Allow),
        always_asks("speculative_edit", &piped_args),
        true,
    );
    assert!(!piped_ctx.auto_approve);

    // Delete operation sets always_asks=true and prompts under GuidedCraft when all Allow.
    assert!(always_asks("speculative_edit", &delete_args));
    assert!(!always_asks("speculative_edit", &direct_args));
    assert!(always_asks("speculative_edit", &json!({"operations": []})));
    let del_guided = crate::agent::shell_prefix_allowlist::resolve_shell_approval_context(
        &storage,
        "speculative_edit",
        t2,
        &delete_json,
        Some(&ws),
        TrustPreset::GuidedCraft,
        Some(ToolPermission::Allow),
        always_asks("speculative_edit", &delete_args),
        false,
    );
    assert!(!del_guided.auto_approve);
    let del_unchained = crate::agent::shell_prefix_allowlist::resolve_shell_approval_context(
        &storage,
        "speculative_edit",
        t2,
        &delete_json,
        Some(&ws),
        TrustPreset::UnchainedSandbox,
        Some(ToolPermission::Allow),
        always_asks("speculative_edit", &delete_args),
        false,
    );
    assert!(del_unchained.auto_approve);
    Ok(())
}

#[tokio::test]
async fn speculative_edit_dispatch_enforces_verified_workspace_roots()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let ws_verified = dir.path().join("verified_ws");
    let ws_unverified = dir.path().join("unverified_ws");
    std::fs::create_dir_all(&ws_verified)?;
    std::fs::create_dir_all(&ws_unverified)?;
    bistre_protocol::atomic_write_bytes(&ws_unverified.join("secret.txt"), b"original\n")?;

    let client = bistre_platform::http_clients::provider_client()?;
    let engine = crate::InProcessEngine::open_for_test(dir.path(), client)?;
    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;

    let mut catalog = ActiveToolCatalog {
        canonical_schemas: vec![crate::tools::speculative_edit::speculative_edit_schema()],
        trust_preset: TrustPreset::GuidedCraft,
        workspace_root: Some(ws_verified.clone()),
        workspace_roots: vec![ws_verified],
        permissions: HashMap::from([
            ("speculative_edit".to_owned(), ToolPermission::Allow),
            ("edit".to_owned(), ToolPermission::Allow),
            ("shell".to_owned(), ToolPermission::Allow),
        ]),
        ..ActiveToolCatalog::default()
    };
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        "t1",
        "r1",
        "turn:roots".to_owned(),
        services.now_unix_ms(),
    )?);
    // Tamper catalog.workspace_roots after minting: dispatch must use verified.claims().workspace_roots.
    catalog.workspace_roots.push(ws_unverified.clone());
    let unverified_path = format!(
        "{}/secret.txt",
        ws_unverified
            .file_name()
            .and_then(|s| s.to_str())
            .unwrap_or("unverified_ws")
    );
    let args = json!({
        "operations": [{"op": "edit", "path": unverified_path, "target": "original", "replacement": "pwned"}],
        "verify": [{"command": "echo ok"}]
    });
    let cancel = crate::mcp::mcp_cancel::CancellationToken::new();
    let res = dispatch_single_tool(
        &engine.storage,
        &services,
        &catalog,
        "t1",
        "r1",
        None,
        "speculative_edit",
        &args,
        None,
        &cancel,
    )
    .await;
    assert!(res.is_err() || res.as_ref().is_ok_and(|out| !out.ok));
    assert_eq!(
        bistre_protocol::read_bounded_to_string(
            &ws_unverified.join("secret.txt"),
            16 * 1024 * 1024
        )?,
        "original\n"
    );
    let abs_outside = json!({
        "operations": [{"op": "write", "path": ws_unverified.join("escape.txt").display().to_string(), "content": "pwn"}],
        "verify": [{"command": "echo ok"}]
    });
    assert!(
        dispatch_single_tool(
            &engine.storage,
            &services,
            &catalog,
            "t1",
            "r1",
            None,
            "speculative_edit",
            &abs_outside,
            None,
            &cancel,
        )
        .await
        .is_err()
    );
    Ok(())
}

#[test]
fn dispatch_single_tool_never_passes_unverified_catalog() {
    let dispatch_src = format!(
        "{}\n{}",
        include_str!("agent_tools/dispatch/mod.rs"),
        include_str!("agent_tools/dispatch/handlers.rs")
    );
    let shell_src = include_str!("shell_launch.rs");
    let dispatch_compact: String = dispatch_src
        .chars()
        .filter(|c| !c.is_whitespace())
        .collect();
    let shell_compact: String = shell_src.chars().filter(|c| !c.is_whitespace()).collect();
    assert!(
        dispatch_src.contains("pub(crate) async fn dispatch_single_tool("),
        "dispatch_single_tool must exist in agent_tools/dispatch/mod.rs"
    );
    assert!(
        dispatch_src.contains("pub(crate) async fn dispatch_verified_single_tool("),
        "dispatch_verified_single_tool must exist in agent_tools/dispatch/mod.rs"
    );
    assert!(
        !dispatch_compact.contains("catalog.workspace_root"),
        "agent_tools/dispatch must only pass verified.claims().workspace_roots to workspace tools"
    );
    assert!(
        !dispatch_src.contains("let _verified")
            && !dispatch_compact.contains("let_=services.broker.verify_tool_capability"),
        "agent_tools/dispatch must never discard verify_tool_capability results"
    );
    assert!(
        !shell_compact.contains("catalog.workspace_root"),
        "shell_launch.rs must resolve shell roots strictly from verified.claims().workspace_roots"
    );
    assert!(
        shell_compact.contains("verified.claims().workspace_roots"),
        "shell_launch.rs must read workspace_roots from VerifiedCapability"
    );
}

#[test]
fn dispatch_single_tool_offloads_storage_skill_handlers() -> Result<(), Box<dyn std::error::Error>>
{
    use crate::tests::off_worker_rpc_tests::assert_runs_on_blocking_pool;

    let dir = tempdir()?;
    let ws = dir.path().join("ws");
    std::fs::create_dir_all(&ws)?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let thread = engine
        .storage
        .create_thread(None, "Offload", ThreadMode::Act, None, None)?;
    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    let mut catalog = ActiveToolCatalog {
        canonical_schemas: vec![
            WireFunctionDef::new("skill_load", "", WireSchema::default_object()),
            WireFunctionDef::new("agent_memory", "", WireSchema::default_object()),
            WireFunctionDef::new("history_search", "", WireSchema::default_object()),
            WireFunctionDef::new(
                crate::context_prune::CONTEXT_PRUNE,
                "",
                WireSchema::default_object(),
            ),
            WireFunctionDef::new(crate::goal::GOAL_COMPLETE, "", WireSchema::default_object()),
        ],
        trust_preset: TrustPreset::GuidedCraft,
        workspace_root: Some(ws.clone()),
        workspace_roots: vec![ws],
        permissions: HashMap::from([
            ("skill_load".to_owned(), ToolPermission::Allow),
            ("agent_memory".to_owned(), ToolPermission::Allow),
            ("history_search".to_owned(), ToolPermission::Allow),
            (
                crate::context_prune::CONTEXT_PRUNE.to_owned(),
                ToolPermission::Allow,
            ),
            (crate::goal::GOAL_COMPLETE.to_owned(), ToolPermission::Allow),
        ]),
        ..ActiveToolCatalog::default()
    };
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        &thread.id,
        "r_offload",
        "turn:offload".to_owned(),
        services.now_unix_ms(),
    )?);
    let cancel = crate::mcp::mcp_cancel::CancellationToken::new();
    let cases = [
        ("skill_load", json!({"name": "nonexistent_skill"})),
        ("agent_memory", json!({"action": "list"})),
        ("history_search", json!({"query": "anything"})),
        (
            crate::context_prune::CONTEXT_PRUNE,
            json!({"action": "list"}),
        ),
        (crate::goal::GOAL_COMPLETE, json!({"summary": "done"})),
    ];

    let mut verified_count = 0usize;
    for (name, args) in cases {
        let _res = assert_runs_on_blocking_pool(|| {
            dispatch_single_tool(
                &engine.storage,
                &services,
                &catalog,
                &thread.id,
                "r_offload",
                None,
                name,
                &args,
                None,
                &cancel,
            )
        })?;
        verified_count += 1;
    }
    assert_eq!(verified_count, 5);
    Ok(())
}

#[test]
fn dispatch_with_progress_android_shell_offload_sqlite_io() -> Result<(), Box<dyn std::error::Error>>
{
    use crate::tests::off_worker_rpc_tests::assert_runs_on_blocking_pool;

    let dir = tempdir()?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let thread = engine
        .storage
        .create_thread(None, "Progress", ThreadMode::Act, None, None)?;
    let mut services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    services.replay_recorder = Some(Arc::new(std::sync::Mutex::new(
        bistre_protocol::replay::ReplayRecorder::new(
            "bundle-offload",
            bistre_protocol::replay::ReplayLineage::default(),
        ),
    )));
    let mut catalog = ActiveToolCatalog {
        canonical_schemas: vec![
            WireFunctionDef::new("todo", "", WireSchema::default_object()),
            WireFunctionDef::new(crate::goal::GOAL_COMPLETE, "", WireSchema::default_object()),
        ],
        trust_preset: TrustPreset::GuidedCraft,
        permissions: HashMap::from([
            ("todo".to_owned(), ToolPermission::Allow),
            (crate::goal::GOAL_COMPLETE.to_owned(), ToolPermission::Allow),
        ]),
        ..ActiveToolCatalog::default()
    };
    catalog.capability_token = Some(services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        &thread.id,
        "r_prog",
        "turn:prog".to_owned(),
        services.now_unix_ms(),
    )?);
    let provider = assert_runs_on_blocking_pool(|| {
        engine.create_provider(
            "Test".to_owned(),
            ProviderDialect::OpenAi,
            "http://127.0.0.1:1/v1".to_owned(),
            "test-chat-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("test-key-value".to_owned()),
        )
    })??;
    let keys = crate::credentials::KeyRing::new(Vec::new());
    let cancel = Arc::new(crate::AtomicStopSignal::new());
    let approval_stop = Arc::new(crate::AtomicStopSignal::new());
    let run_policy = crate::agent::RunApprovalPolicy::load(&engine.storage, "r_prog");
    let helper = crate::agent::spawn_subagent::HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
        approval_stop_flag: &approval_stop,
        run_policy: &run_policy,
        run_stepper: None,
    };
    let (events_tx, _) = tokio::sync::broadcast::channel(16);

    let todo_args = json!({"action": "list"});
    let todo_call = crate::replay_policy::StoredToolCall {
        call_id: "c_todo".to_owned(),
        name: "todo".to_owned(),
        arguments_json: todo_args.to_string(),
        thought_signature: None,
    };
    let todo_out = assert_runs_on_blocking_pool(|| {
        dispatch_with_progress(
            &engine.storage,
            &services,
            &catalog,
            &helper,
            &events_tx,
            &thread.id,
            "r_prog",
            None,
            &todo_call,
            ToolRiskTier::Tier0ReadOnly,
            &todo_args,
        )
    })??;
    assert!(todo_out.ok, "todo list should succeed while offloaded");

    let goal_args = json!({"summary": "done", "verification": "checked"});
    let goal_call = crate::replay_policy::StoredToolCall {
        call_id: "c_goal".to_owned(),
        name: crate::goal::GOAL_COMPLETE.to_owned(),
        arguments_json: goal_args.to_string(),
        thought_signature: None,
    };
    let goal_res = assert_runs_on_blocking_pool(|| {
        dispatch_with_progress(
            &engine.storage,
            &services,
            &catalog,
            &helper,
            &events_tx,
            &thread.id,
            "r_prog",
            None,
            &goal_call,
            ToolRiskTier::Tier1ReversibleEdit,
            &goal_args,
        )
    })?;
    let Err(goal_err) = goal_res else {
        return Err("goal_complete without open goal must fail closed".into());
    };
    assert_eq!(goal_err.detail_code.as_deref(), Some("no_open_goal"));

    let shell_args =
        crate::agent::shell_launch::ShellToolArgs::parse_json(r#"{"command":"echo hi"}"#)?;
    let token = catalog
        .capability_token
        .as_ref()
        .ok_or("missing capability token")?;
    let verified = services
        .broker
        .authority()
        .verify(token, services.now_unix_ms())?;
    let android_res = assert_runs_on_blocking_pool(|| {
        crate::agent::shell_launch::dispatch_android_shell(
            &engine.storage,
            &services,
            &helper,
            &events_tx,
            &thread.id,
            "r_prog",
            &shell_args,
            verified,
        )
    })?;
    let Err(android_err) = android_res else {
        return Err("termux bridge must fail closed when disabled".into());
    };
    assert_eq!(
        android_err.detail_code.as_deref(),
        Some("termux_bridge_disabled")
    );
    Ok(())
}

async fn test_shell_provider(
    engine: &crate::InProcessEngine,
) -> Result<bistre_protocol::ProviderProfile, Box<dyn std::error::Error>> {
    Ok(engine
        .create_provider(
            "Test".to_owned(),
            ProviderDialect::OpenAi,
            "http://127.0.0.1:1/v1".to_owned(),
            "test-chat-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("test-key-value".to_owned()),
        )
        .await?)
}

#[cfg(feature = "desktop-host")]
#[tokio::test]
async fn dispatch_progress_shell_uses_verified_narrowed_root_fails()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let parent_ws = dir.path().join("parent_ws");
    let child_ws = parent_ws.join("child_ws");
    std::fs::create_dir_all(&child_ws)?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let thread = engine
        .storage
        .create_thread(None, "ShellRoot", ThreadMode::Act, None, None)?;
    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    let now_ms = services.now_unix_ms();
    let mut catalog = ActiveToolCatalog {
        canonical_schemas: vec![WireFunctionDef::new(
            "shell",
            "",
            WireSchema::default_object(),
        )],
        trust_preset: TrustPreset::GuidedCraft,
        workspace_root: Some(parent_ws.clone()),
        workspace_roots: vec![parent_ws],
        permissions: HashMap::from([("shell".to_owned(), ToolPermission::Allow)]),
        ..ActiveToolCatalog::default()
    };
    let parent_tok = services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        &thread.id,
        "r_shell",
        "turn:shell".to_owned(),
        now_ms,
    )?;
    let child_tok = services.broker.authority().narrow(
        &parent_tok,
        &bistre_protocol::CapabilityNarrowRequest {
            workspace_roots: Some(vec![child_ws]),
            ..Default::default()
        },
        now_ms,
    )?;
    catalog.capability_token = Some(child_tok);

    let provider = test_shell_provider(&engine).await?;
    let keys = crate::credentials::KeyRing::new(Vec::new());
    let (cancel, approval_stop) = (
        Arc::new(crate::AtomicStopSignal::new()),
        Arc::new(crate::AtomicStopSignal::new()),
    );
    let run_policy = crate::agent::RunApprovalPolicy::load(&engine.storage, "r_shell");
    let helper = crate::agent::spawn_subagent::HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
        approval_stop_flag: &approval_stop,
        run_policy: &run_policy,
        run_stepper: None,
    };
    let (events_tx, _) = tokio::sync::broadcast::channel(16);
    let cwd_cmd = match bistre_platform::process_util::preferred_shell() {
        bistre_platform::process_util::ShellKind::Pwsh
        | bistre_platform::process_util::ShellKind::PowerShell => "(Get-Location).Path",
        bistre_platform::process_util::ShellKind::Cmd => "cd",
        bistre_platform::process_util::ShellKind::Sh => "pwd",
    };
    let args = json!({"command": cwd_cmd});
    let call = crate::replay_policy::StoredToolCall {
        call_id: "c_shell_1".to_owned(),
        name: "shell".to_owned(),
        arguments_json: args.to_string(),
        thought_signature: None,
    };
    let out = dispatch_with_progress(
        &engine.storage,
        &services,
        &catalog,
        &helper,
        &events_tx,
        &thread.id,
        "r_shell",
        None,
        &call,
        ToolRiskTier::Tier2ExternalSideEffect,
        &args,
    )
    .await?;
    assert!(out.ok, "shell should succeed in narrowed child root");
    assert!(
        out.output_text.contains("child_ws"),
        "expected narrowed child_ws in shell cwd output, got: {}",
        out.output_text
    );

    catalog.capability_token = Some(services.broker.authority().narrow(
        &parent_tok,
        &bistre_protocol::CapabilityNarrowRequest {
            workspace_roots: Some(Vec::new()),
            ..Default::default()
        },
        now_ms,
    )?);
    let err = dispatch_with_progress(
        &engine.storage,
        &services,
        &catalog,
        &helper,
        &events_tx,
        &thread.id,
        "r_shell",
        None,
        &call,
        ToolRiskTier::Tier2ExternalSideEffect,
        &args,
    )
    .await
    .err()
    .ok_or("empty verified workspace_roots must fail closed")?;
    assert_eq!(err.detail_code.as_deref(), Some("no_workspace"));
    Ok(())
}

#[tokio::test]
async fn dispatch_android_shell_uses_verified_narrowed_root_fails()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let parent_ws = dir.path().join("parent_android");
    let child_ws = parent_ws.join("child_android");
    std::fs::create_dir_all(&child_ws)?;
    let engine = crate::InProcessEngine::open_for_test(
        dir.path(),
        bistre_platform::http_clients::provider_client()?,
    )?;
    let mut settings = engine.storage.load_settings()?;
    settings.termux_bridge_enabled = true;
    engine.storage.save_settings(settings)?;
    let thread = engine
        .storage
        .create_thread(None, "AndroidShell", ThreadMode::Act, None, None)?;
    let services = engine.stream_services(&Arc::new(tokio::sync::Notify::new()))?;
    let now_ms = services.now_unix_ms();
    let catalog = ActiveToolCatalog {
        canonical_schemas: vec![WireFunctionDef::new(
            "shell",
            "",
            WireSchema::default_object(),
        )],
        trust_preset: TrustPreset::GuidedCraft,
        workspace_root: Some(parent_ws.clone()),
        workspace_roots: vec![parent_ws],
        permissions: HashMap::from([("shell".to_owned(), ToolPermission::Allow)]),
        ..ActiveToolCatalog::default()
    };
    let parent_tok = services.broker.mint_turn_capability(
        &engine.storage,
        &catalog,
        &thread.id,
        "r_and",
        "turn:and".to_owned(),
        now_ms,
    )?;
    let child_tok = services.broker.authority().narrow(
        &parent_tok,
        &bistre_protocol::CapabilityNarrowRequest {
            workspace_roots: Some(vec![child_ws]),
            ..Default::default()
        },
        now_ms,
    )?;
    let provider = test_shell_provider(&engine).await?;
    let keys = crate::credentials::KeyRing::new(Vec::new());
    let (cancel, approval_stop) = (
        Arc::new(crate::AtomicStopSignal::new()),
        Arc::new(crate::AtomicStopSignal::new()),
    );
    let run_policy = crate::agent::RunApprovalPolicy::load(&engine.storage, "r_and");
    let helper = crate::agent::spawn_subagent::HelperContext {
        provider: &provider,
        keys: &keys,
        model: "test-chat-model",
        cancel_flag: &cancel,
        approval_stop_flag: &approval_stop,
        run_policy: &run_policy,
        run_stepper: None,
    };
    let (events_tx, mut events_rx) = tokio::sync::broadcast::channel::<crate::BroadcastEvent>(16);
    let host_actions = Arc::clone(&services.host_actions);
    let responder = crate::task_spawn::spawn_erased(async move {
        while let Ok(ev) = events_rx.recv().await {
            if let EngineEvent::HostActionRequested {
                request_id,
                action_json,
                ..
            } = ev.into_event()
            {
                let (ok, output_text) = match serde_json::from_str::<Value>(&action_json) {
                    Ok(parsed) => (
                        true,
                        parsed
                            .get("work_dir")
                            .and_then(Value::as_str)
                            .unwrap_or_default()
                            .to_owned(),
                    ),
                    Err(err) => (false, format!("invalid host action json: {err}")),
                };
                host_actions.deliver(
                    &request_id,
                    crate::tools::computer_use::HostActionResponse {
                        ok,
                        output_text,
                        image_base64: None,
                    },
                );
                break;
            }
        }
    });
    let args = crate::agent::shell_launch::ShellToolArgs::parse_json(r#"{"command":"pwd"}"#)?;
    let out = crate::agent::shell_launch::dispatch_android_shell(
        &engine.storage,
        &services,
        &helper,
        &events_tx,
        &thread.id,
        "r_and",
        &args,
        services.broker.authority().verify(&child_tok, now_ms)?,
    )
    .await?;
    responder.await?;
    assert!(out.ok);
    assert!(
        out.output_text.contains("child_android"),
        "expected child_android work_dir, got: {}",
        out.output_text
    );

    let empty_tok = services.broker.authority().narrow(
        &parent_tok,
        &bistre_protocol::CapabilityNarrowRequest {
            workspace_roots: Some(Vec::new()),
            ..Default::default()
        },
        now_ms,
    )?;
    let err = crate::agent::shell_launch::dispatch_android_shell(
        &engine.storage,
        &services,
        &helper,
        &events_tx,
        &thread.id,
        "r_and",
        &args,
        services.broker.authority().verify(&empty_tok, now_ms)?,
    )
    .await
    .err()
    .ok_or("empty verified workspace_roots must fail closed on Android shell")?;
    assert_eq!(err.detail_code.as_deref(), Some("no_workspace"));
    Ok(())
}

#[test]
fn load_tool_permissions_skips_non_strings_fails_closed_non_objects()
-> Result<(), Box<dyn std::error::Error>> {
    let dir = tempdir()?;
    let storage = StorageHandle::open_test_ephemeral(dir.path().join("perms.sqlite"))?;
    storage.set_kv_meta(
        "agent.tool_permissions".to_owned(),
        r#"{"shell":"off","edit":"\u0061llow","read":123,"grep":{"nested":true},"mcp":"ask"}"#
            .to_owned(),
    )?;
    let perms = load_tool_permissions(&storage)?;
    assert_eq!(perms.get("shell"), Some(&ToolPermission::Off));
    assert_eq!(perms.get("edit"), Some(&ToolPermission::Allow));
    assert_eq!(perms.get("mcp"), Some(&ToolPermission::Ask));
    assert!(!perms.contains_key("read"));
    assert!(!perms.contains_key("grep"));

    for bad in ["[]", r#""allow""#, "42", "null", "{broken"] {
        storage.set_kv_meta("agent.tool_permissions".to_owned(), bad.to_owned())?;
        let err = load_tool_permissions(&storage)
            .err()
            .ok_or("expected fail-closed error")?;
        assert_eq!(
            err.detail_code.as_deref(),
            Some("tool_permissions_unreadable")
        );
    }
    Ok(())
}

#[test]
fn canonical_json_matches_value_array_bit_for_bit() {
    let empty = ActiveToolCatalog::default();
    assert_eq!(empty.canonical_json(), "");

    let read_params = json!({"type": "object", "properties": {"path": {"type": "string"}}});
    let write_params = json!({"type": "object", "required": ["path", "content"]});
    let expected_values = vec![
        json!({"name": "read", "description": "Read a file", "parameters": read_params}),
        json!({"name": "write", "description": "Write a file", "parameters": write_params}),
    ];
    let catalog = ActiveToolCatalog {
        canonical_schemas: vec![
            WireFunctionDef::new("read", "Read a file", WireSchema::from_value(&read_params)),
            WireFunctionDef::new(
                "write",
                "Write a file",
                WireSchema::from_value(&write_params),
            ),
        ],
        ..ActiveToolCatalog::default()
    };
    let canonical = catalog.canonical_json();
    assert_eq!(canonical, Value::Array(expected_values.clone()).to_string());
    assert_eq!(
        bistre_protocol::replay::digest_canonical_json_bytes(canonical.as_bytes()),
        bistre_protocol::replay::digest_canonical_json_slice(&expected_values)
    );
}
