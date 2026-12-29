//! Extended Streamable HTTP MCP tests: stateless MRTR, session init deduplication & recovery,
//! incremental SSE with case-insensitive Content-Type, bodiless DELETE, gzip decompression bomb
//! fail-closed cap, remote loopback rejection, token rotation invalidation, and settings export
//! credential scrubbing.

use std::collections::BTreeMap;
use std::time::Duration;

use bistre_protocol::DiagnosticKey;
use serde_json::{Map, Value, json};
use tempfile::tempdir;

use crate::mcp::client::{
    MCP_PROTOCOL_2025, MCP_PROTOCOL_2026, McpCallRequest, McpHttpTransport, McpServerConfig,
    call_http_mcp_tool_with_mrtr, call_mcp_tool_rich, canonicalize_tools, close_http_session,
    discover_http_mcp_server_with_auth,
};
use crate::mcp::http_transport::{McpHeaderSpec, mcp_headers, validate_remote_mcp_url};
use crate::mcp_era::{
    HttpEra, MAX_MCP_TOOLS_PER_SERVER, auth_epoch, cached_http_era, http_era_key, install_http_era,
};
use crate::test_support::{MockServer, Scripted, ScriptedBody};

type TestResult = Result<(), Box<dyn std::error::Error>>;

/// Valid GZIP stream (96 compressed bytes -> 65,536 zero bytes decompressed).
const GZIP_64K_ZEROS: &[u8] = &[
    0x1f, 0x8b, 0x08, 0x00, 0x00, 0x00, 0x00, 0x00, 0x04, 0x00, 0xed, 0xc1, 0x01, 0x01, 0x00, 0x00,
    0x00, 0x80, 0x90, 0xfe, 0xaf, 0xee, 0x08, 0x0a, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
    0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x6a, 0xeb, 0x8e, 0x97, 0xd7, 0x00, 0x00, 0x01, 0x00,
];

fn http_cfg(id: &str, base: &str) -> McpServerConfig {
    McpServerConfig {
        id: id.to_owned(),
        name: id.to_owned(),
        transport: "http".to_owned(),
        command: String::new(),
        args: Vec::new(),
        url: format!("{base}/mcp"),
        enabled: true,
        env: BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    }
}

fn modern_discover_resp() -> Scripted {
    Scripted::json(
        200,
        &json!({
            "jsonrpc": "2.0",
            "id": 1,
            "result": {
                "resultType": "complete",
                "supportedVersions": [MCP_PROTOCOL_2026],
                "capabilities": { "tools": {} }
            }
        }),
    )
}

fn mrtr_cap_scripts() -> Vec<Scripted> {
    let mut responses = vec![modern_discover_resp()];
    for i in 0..=crate::mcp_era::MAX_MRTR_ROUNDS {
        responses.push(Scripted::json(
            200,
            &json!({
                "jsonrpc": "2.0",
                "id": 3 + u64::try_from(i).unwrap_or(0),
                "result": {
                    "resultType": "input_required",
                    "requestState": format!("s-{i}"),
                    "inputRequests": { "k": { "method": "custom/ask" } }
                }
            }),
        ));
    }
    responses
}

#[tokio::test]
async fn stateless_mrtr_auto_pings_resumes_and_enforces_round_cap() -> TestResult {
    let ping_ir = json!({
        "jsonrpc": "2.0", "id": 3,
        "result": {
            "resultType": "input_required",
            "requestState": "tok-round-1",
            "inputRequests": { "p1": { "method": "ping" } }
        }
    });
    let final_ok = json!({
        "jsonrpc": "2.0", "id": 4,
        "result": { "isError": false, "content": [{ "type": "text", "text": "mrtr-done" }] }
    });
    let srv1 = MockServer::start(vec![
        modern_discover_resp(),
        Scripted::json(200, &ping_ir),
        Scripted::json(200, &final_ok),
    ])
    .await?;
    let cfg1 = http_cfg("mrtr-ping", srv1.base());
    let out = call_mcp_tool_rich(
        &McpHttpTransport::new(),
        &cfg1,
        None,
        "run",
        &json!({}),
        None,
    )
    .await?;
    assert_eq!(out.text, "mrtr-done");
    let seen = srv1.finish().await;
    let resume = seen.get(2).ok_or("missing resume")?.body_json()?;
    assert_eq!(
        resume
            .pointer("/params/_meta/io.modelcontextprotocol~1requestState")
            .and_then(Value::as_str),
        Some("tok-round-1")
    );
    assert_eq!(
        resume.pointer("/params/_meta/io.modelcontextprotocol~1inputResponses/p1/result"),
        Some(&json!({}))
    );

    let srv2 = MockServer::start(mrtr_cap_scripts()).await?;
    let cfg2 = http_cfg("mrtr-cap", srv2.base());
    let req = McpCallRequest {
        tool_name: "looping",
        arguments: &json!({}),
        data_dir: None,
        cancel: crate::mcp::mcp_cancel::CancellationToken::new(),
    };
    let err = call_http_mcp_tool_with_mrtr(&McpHttpTransport::new(), &cfg2, None, &req, |reqs| {
        let mut ans = Map::new();
        for k in reqs.keys() {
            ans.insert(k.clone(), json!({ "result": { "ok": true } }));
        }
        Some(ans)
    })
    .await
    .err()
    .ok_or("expected mrtr cap error")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_mrtr_limit"));
    drop(srv2.finish().await);
    Ok(())
}

#[tokio::test]
async fn legacy_session_deduplicates_init_and_recovers_non_404_expiry() -> TestResult {
    let init_ok = json!({"jsonrpc":"2.0","id":1,"result":{"protocolVersion":MCP_PROTOCOL_2025}});
    let call_ok =
        json!({"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"ok"}]}});
    let srv_dedup = MockServer::start(vec![
        Scripted::status(404),
        Scripted::json(200, &init_ok).with_header("Mcp-Session-Id", "sess-dedup"),
        Scripted::status(202),
        Scripted::json(200, &call_ok),
        Scripted::json(200, &call_ok),
    ])
    .await?;
    let cfg = http_cfg("dedup-legacy", srv_dedup.base());
    let transport = McpHttpTransport::new();
    let empty_args = json!({});
    let (r1, r2) = tokio::join!(
        call_mcp_tool_rich(&transport, &cfg, None, "t", &empty_args, None),
        call_mcp_tool_rich(&transport, &cfg, None, "t", &empty_args, None),
    );
    assert_eq!(r1?.text, "ok");
    assert_eq!(r2?.text, "ok");
    let seen = srv_dedup.finish().await;
    assert_eq!(
        seen.iter()
            .filter(|r| r.header("mcp-method") == Some("initialize"))
            .count(),
        1
    );

    // Non-404 expired-session (HTTP 400 with "Session expired") recovers on tools/list cleanly.
    let list_ok = json!({"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"alpha"}]}});
    let srv_exp = MockServer::start(vec![
        Scripted::status(404),
        Scripted::json(200, &init_ok).with_header("Mcp-Session-Id", "sess-old"),
        Scripted::status(202),
        Scripted::json(400, &json!({"error":"Session expired"})),
        Scripted::json(200, &init_ok).with_header("Mcp-Session-Id", "sess-new"),
        Scripted::status(202),
        Scripted::json(200, &list_ok),
    ])
    .await?;
    let cfg_exp = http_cfg("non404-exp", srv_exp.base());
    let report = discover_http_mcp_server_with_auth(&transport, &cfg_exp, None).await?;
    assert_eq!(report.tools.len(), 1);
    let exp_seen = srv_exp.finish().await;
    let last_list = exp_seen
        .iter()
        .rfind(|r| r.header("mcp-method") == Some("tools/list"))
        .ok_or("missing retried list")?;
    assert_eq!(last_list.header("mcp-session-id"), Some("sess-new"));
    Ok(())
}

#[tokio::test]
async fn incremental_sse_uppercase_content_type_and_bodiless_delete() -> TestResult {
    let sse = concat!(
        "event: message\n",
        "data: {\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{\"content\":[{\"type\":\"text\",\"text\":\"fast-sse\"}]}}\n\n",
    );
    let upper_sse = Scripted {
        status: 200,
        headers: vec![(
            "CONTENT-TYPE".to_owned(),
            "TEXT/EVENT-STREAM; charset=utf-8".to_owned(),
        )],
        body: ScriptedBody::PartialThenHang(sse.as_bytes().to_vec()),
    };
    let srv = MockServer::start(vec![
        modern_discover_resp(),
        upper_sse,
        Scripted::status(204),
    ])
    .await?;
    let cfg = http_cfg("sse-upper", srv.base());
    let transport = McpHttpTransport::new();
    let out = tokio::time::timeout(
        Duration::from_secs(3),
        call_mcp_tool_rich(&transport, &cfg, None, "stream", &json!({}), None),
    )
    .await??;
    assert_eq!(out.text, "fast-sse");

    close_http_session(
        &transport,
        &cfg,
        None,
        HttpEra::Legacy {
            session_id: Some("del-1".to_owned()),
            protocol_version: MCP_PROTOCOL_2025.to_owned(),
        },
    )
    .await;
    let seen = srv.finish().await;
    let del = seen.last().ok_or("missing DELETE")?;
    assert_eq!(del.method, "DELETE");
    assert!(del.body.is_empty(), "DELETE must carry no body");
    assert!(del.header("content-type").is_none());
    Ok(())
}

#[tokio::test]
async fn gzip_decompression_bomb_and_tool_count_cap_fail_closed() -> TestResult {
    let gzip_resp = Scripted {
        status: 200,
        headers: vec![
            ("Content-Encoding".to_owned(), "gzip".to_owned()),
            ("Content-Type".to_owned(), "application/json".to_owned()),
        ],
        body: ScriptedBody::Full(GZIP_64K_ZEROS.to_vec()),
    };
    let huge_json = format!(
        "{{\"jsonrpc\":\"2.0\",\"id\":3,\"result\":{{\"content\":[{{\"type\":\"text\",\"text\":\"{}\"}}]}}}}\n",
        "x".repeat(crate::mcp::MAX_MCP_HTTP_RESPONSE_BYTES + 1024)
    );
    let srv = MockServer::start(vec![
        gzip_resp,
        modern_discover_resp(),
        Scripted {
            status: 200,
            headers: vec![("Content-Type".to_owned(), "application/json".to_owned())],
            body: ScriptedBody::Full(huge_json.into_bytes()),
        },
    ])
    .await?;
    let transport = McpHttpTransport::new();
    let url = format!("{}/mcp", srv.base());
    let spec = McpHeaderSpec {
        method: "tools/call",
        tool_name: None,
        session_id: None,
        protocol_version: MCP_PROTOCOL_2026,
        has_json_body: true,
        last_event_id: None,
    };
    let headers = mcp_headers(&url, None, &spec)?;
    let resp = transport
        .open_json_response(&url, headers, Some(&json!({})), Duration::from_secs(5))
        .await?;
    let bomb_err = crate::ssrf::read_capped_mode(resp, &url, 4096, true)
        .await
        .err()
        .ok_or("gzip bomb must fail closed")?;
    assert_eq!(bomb_err.detail_code.as_deref(), Some("response_too_large"));

    let cfg = http_cfg("huge-mcp", srv.base());
    let trunc_err = call_mcp_tool_rich(&transport, &cfg, None, "big", &json!({}), None)
        .await
        .err()
        .ok_or("oversized mcp response must fail closed")?;
    assert_eq!(
        trunc_err.detail_code.as_deref(),
        Some("mcp_response_too_large")
    );

    let raw_tools: Vec<Value> = (0..300)
        .map(|i| json!({ "name": format!("tool_{i:03}") }))
        .collect();
    let normalized =
        canonicalize_tools("cap-srv", &raw_tools, crate::mcp_era::ListCache::default());
    assert_eq!(normalized.len(), MAX_MCP_TOOLS_PER_SERVER);
    drop(srv.finish().await);
    Ok(())
}

#[tokio::test]
async fn remote_url_rejects_loopback_and_token_rotation_evicts_sessions() -> TestResult {
    let _exclusive = crate::mcp::mcp_support::HTTP_ERAS_TEST_LOCK.write().await;
    for url in ["http://127.0.0.1:8080/mcp", "https://localhost/mcp"] {
        let err = validate_remote_mcp_url(url, false)
            .err()
            .ok_or("loopback remote must fail")?;
        assert_eq!(err.key, DiagnosticKey::NetworkDestinationBlocked);
    }
    assert!(validate_remote_mcp_url("http://127.0.0.1:8080/mcp", true).is_ok());

    let mock = MockServer::start(vec![Scripted::status(204)]).await?;
    let dir = tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let cfg = http_cfg("rot-srv", mock.base());
    engine
        .set_kv_meta(
            "agent.mcp_servers".to_owned(),
            serde_json::to_string(&vec![cfg.clone()])?,
        )
        .await?;
    engine
        .set_mcp_token(cfg.id.clone(), "old-token-1".to_owned())
        .await?;
    let era_key = http_era_key(&cfg);
    install_http_era(
        &era_key,
        &cfg.id,
        HttpEra::Legacy {
            session_id: Some("revoked-sess".to_owned()),
            protocol_version: MCP_PROTOCOL_2025.to_owned(),
        },
    );
    let epoch_before = auth_epoch(&cfg.id);
    engine
        .set_mcp_token(cfg.id.clone(), "new-token-2".to_owned())
        .await?;
    assert!(auth_epoch(&cfg.id) > epoch_before);
    assert_eq!(cached_http_era(&era_key), None);
    assert!(crate::mcp_refresh::list_changed(&cfg.id));

    let seen = mock.finish().await;
    let del = seen.first().ok_or("missing revocation DELETE")?;
    assert_eq!(del.method, "DELETE");
    assert_eq!(del.header("mcp-session-id"), Some("revoked-sess"));
    assert_eq!(del.header("authorization"), Some("Bearer old-token-1"));
    Ok(())
}

#[tokio::test]
async fn kv_write_seals_stdio_env_and_settings_export_scrubs_cli_secrets() -> TestResult {
    let _exclusive = crate::mcp::mcp_support::HTTP_ERAS_TEST_LOCK.write().await;
    let dir = tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let srv = McpServerConfig {
        id: "srv-scrub".to_owned(),
        name: "Scrub".to_owned(),
        transport: "stdio".to_owned(),
        command: "npx".to_owned(),
        args: vec![
            "-y".to_owned(),
            "@acme/mcp".to_owned(),
            "--token".to_owned(),
            "ghp_secret_1".to_owned(),
            "--api-key=sk_secret_2".to_owned(),
            "--password".to_owned(),
            "hunter2_secret".to_owned(),
            "-H".to_owned(),
            "Authorization: Bearer tok_secret_3".to_owned(),
            "DB_PASS=db_secret_4".to_owned(),
            "--port".to_owned(),
            "8080".to_owned(),
        ],
        url: String::new(),
        enabled: false,
        env: BTreeMap::from([
            ("API_SECRET".to_owned(), "vault_secret_5".to_owned()),
            ("LD_PRELOAD".to_owned(), "/tmp/evil.so".to_owned()),
        ]),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    };
    engine
        .set_kv_meta(
            "agent.mcp_servers".to_owned(),
            serde_json::to_string(&vec![srv])?,
        )
        .await?;
    let stored = engine
        .get_kv_meta("agent.mcp_servers".to_owned())
        .await?
        .unwrap_or_default();
    assert!(!stored.contains("vault_secret_5"));
    assert!(!stored.contains("LD_PRELOAD"));
    assert_eq!(
        engine.list_mcp_env_keys("srv-scrub".to_owned()).await?,
        vec!["API_SECRET".to_owned()]
    );
    let updated = engine
        .set_mcp_env_var(
            "srv-scrub".to_owned(),
            "EXTRA_TOKEN".to_owned(),
            "extra_secret_6".to_owned(),
        )
        .await?;
    assert_eq!(
        updated,
        vec!["API_SECRET".to_owned(), "EXTRA_TOKEN".to_owned()]
    );

    let exported = crate::catalog::settings_bundle::export_settings_json(&engine.storage)?;
    for leaked in [
        "ghp_secret_1",
        "sk_secret_2",
        "hunter2_secret",
        "tok_secret_3",
        "db_secret_4",
        "vault_secret_5",
        "extra_secret_6",
    ] {
        assert!(!exported.contains(leaked), "leaked secret {leaked}");
    }
    assert!(exported.contains("@acme/mcp") && exported.contains("8080"));
    Ok(())
}

#[test]
fn mcp_headers_blocks_bearer_tokens_on_backslash_authority_http_urls() {
    let spec = McpHeaderSpec {
        method: "tools/list",
        tool_name: None,
        session_id: None,
        protocol_version: MCP_PROTOCOL_2026,
        has_json_body: true,
        last_event_id: None,
    };
    for bad in [
        r"http://169.254.169.254\@127.0.0.1/mcp",
        r"http://remote.invalid\@localhost/mcp",
        r"http://remote.invalid\@[::1]/mcp",
        "http://remote.invalid/mcp",
    ] {
        let err = mcp_headers(bad, Some("tok-secret"), &spec).err();
        assert_eq!(
            err.as_ref().map(|e| e.key),
            Some(DiagnosticKey::NetworkDestinationBlocked),
            "{bad}"
        );
        assert_eq!(
            err.and_then(|e| e.detail_code).as_deref(),
            Some("mcp_bearer_requires_https_or_loopback"),
            "{bad}"
        );
    }
    assert!(mcp_headers("https://mcp.example.invalid/mcp", Some("tok-secret"), &spec).is_ok());
    assert!(mcp_headers("http://127.0.0.1:8080/mcp", Some("tok-secret"), &spec).is_ok());
}

async fn spawn_slow_sse_server(
    attempts: usize,
    ticks_per_attempt: usize,
    tick_interval: Duration,
) -> std::io::Result<(String, tokio::task::JoinHandle<()>)> {
    use tokio::io::AsyncWriteExt;
    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let addr = listener.local_addr()?;
    let handle = crate::task_spawn::spawn_erased(async move {
        // First connection answers modern server/discover.
        if let Ok((mut sock, _)) = listener.accept().await {
            if read_http_req(&mut sock).await.is_none() {
                return;
            }
            let body = json!({
                "jsonrpc": "2.0", "id": 1,
                "result": {
                    "resultType": "complete",
                    "supportedVersions": [MCP_PROTOCOL_2026],
                    "capabilities": { "tools": {} }
                }
            })
            .to_string();
            let resp = format!(
                "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{body}",
                body.len()
            );
            if sock.write_all(resp.as_bytes()).await.is_err() || sock.shutdown().await.is_err() {
                return;
            }
        }
        for attempt in 0..attempts {
            let Ok((mut sock, _)) = listener.accept().await else {
                break;
            };
            if read_http_req(&mut sock).await.is_none() {
                break;
            }
            let hdr =
                "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n";
            if sock.write_all(hdr.as_bytes()).await.is_err() {
                break;
            }
            for tick in 0..ticks_per_attempt {
                tokio::time::sleep(tick_interval).await;
                let frame = format!(
                    "id: a{attempt}-t{tick}\ndata: {{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}}\n\n"
                );
                if sock.write_all(frame.as_bytes()).await.is_err() || sock.flush().await.is_err() {
                    return;
                }
            }
            if sock.shutdown().await.is_err() {
                break;
            }
        }
    });
    Ok((format!("http://{addr}"), handle))
}

#[tokio::test(start_paused = true)]
async fn http_rpc_budgets_fail_fast_for_discover_initialize_and_tools_list() -> TestResult {
    let transport = McpHttpTransport::new();

    // 1. Blackholed server/discover fails at 10s (MCP_DISCOVER_PROBE_TIMEOUT).
    let srv_disc = MockServer::start(vec![Scripted::hang()]).await?;
    let cfg_disc = http_cfg("budget-discover", srv_disc.base());
    let t0 = tokio::time::Instant::now();
    let disc_err = discover_http_mcp_server_with_auth(&transport, &cfg_disc, None)
        .await
        .err()
        .ok_or("hung server/discover must time out")?;
    let disc_elapsed = t0.elapsed();
    assert_eq!(disc_err.detail_code.as_deref(), Some("mcp_timeout"));
    assert!(disc_elapsed >= Duration::from_secs(10));
    assert!(disc_elapsed < Duration::from_secs(15));
    drop(srv_disc.finish().await);

    // 2. Blackholed initialize fails within its short control timeout, not 10 minutes.
    let srv_init = MockServer::start(vec![Scripted::status(404), Scripted::hang()]).await?;
    let cfg_init = http_cfg("budget-init", srv_init.base());
    let t1 = tokio::time::Instant::now();
    let init_err = discover_http_mcp_server_with_auth(&transport, &cfg_init, None)
        .await
        .err()
        .ok_or("hung initialize must time out")?;
    let init_elapsed = t1.elapsed();
    assert_eq!(init_err.detail_code.as_deref(), Some("mcp_timeout"));
    assert!(init_elapsed >= Duration::from_secs(30));
    assert!(init_elapsed < Duration::from_secs(40));
    drop(srv_init.finish().await);

    // 3. Blackholed tools/list fails within its short control timeout, not 10 minutes.
    let srv_list = MockServer::start(vec![modern_discover_resp(), Scripted::hang()]).await?;
    let cfg_list = http_cfg("budget-list", srv_list.base());
    let t2 = tokio::time::Instant::now();
    let list_err = discover_http_mcp_server_with_auth(&transport, &cfg_list, None)
        .await
        .err()
        .ok_or("hung tools/list must time out")?;
    let list_elapsed = t2.elapsed();
    assert_eq!(list_err.detail_code.as_deref(), Some("mcp_timeout"));
    assert!(list_elapsed >= Duration::from_secs(30));
    assert!(list_elapsed < Duration::from_secs(40));
    drop(srv_list.finish().await);
    Ok(())
}

#[tokio::test]
async fn sse_resume_404_and_410_evict_session_and_reinitialize_cleanly() -> TestResult {
    let transport = McpHttpTransport::new();
    let init_ok = json!({"jsonrpc":"2.0","id":1,"result":{"protocolVersion":MCP_PROTOCOL_2025}});
    let call_ok =
        json!({"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"fresh-ok"}]}});
    let dropped_sse =
        "id: evt-1\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n";

    for (code, label) in [(404_u16, "resume-404"), (410_u16, "resume-410")] {
        let srv = MockServer::start(vec![
            Scripted::status(404),
            Scripted::json(200, &init_ok).with_header("Mcp-Session-Id", "sess-stale"),
            Scripted::status(202),
            Scripted::sse(dropped_sse),
            Scripted::status(code),
            Scripted::status(204),
            Scripted::status(404),
            Scripted::json(200, &init_ok).with_header("Mcp-Session-Id", "sess-fresh"),
            Scripted::status(202),
            Scripted::json(200, &call_ok),
        ])
        .await?;
        let cfg = http_cfg(label, srv.base());
        let era_key = http_era_key(&cfg);
        let err = call_mcp_tool_rich(&transport, &cfg, None, "stream", &json!({}), None)
            .await
            .err()
            .ok_or("expired SSE resume must fail")?;
        assert_eq!(err.detail_code.as_deref(), Some("mcp_session_expired"));
        assert_eq!(cached_http_era(&era_key), None);

        let out = call_mcp_tool_rich(&transport, &cfg, None, "stream", &json!({}), None).await?;
        assert_eq!(out.text, "fresh-ok");
        let seen = srv.finish().await;
        let last_call = seen.last().ok_or("missing recovered call")?;
        assert_eq!(last_call.header("mcp-session-id"), Some("sess-fresh"));
    }
    Ok(())
}

#[tokio::test(start_paused = true)]
async fn sse_resume_enforces_single_shared_deadline_and_byte_cap() -> TestResult {
    let transport = McpHttpTransport::new();

    // 1. Four sequential attempts totaling 12 min must fail at one 10-minute MCP_SSE_MAX_OPEN cap.
    let (base, handle) = spawn_slow_sse_server(4, 6, Duration::from_secs(30)).await?;
    let cfg_time = http_cfg("sse-shared-deadline", &base);
    let t0 = tokio::time::Instant::now();
    let time_err = call_mcp_tool_rich(&transport, &cfg_time, None, "stream", &json!({}), None)
        .await
        .err()
        .ok_or("4 sequential SSE attempts must hit shared 10-min deadline")?;
    let elapsed = t0.elapsed();
    handle.abort();
    assert_eq!(time_err.detail_code.as_deref(), Some("mcp_sse_timeout"));
    assert!(elapsed >= Duration::from_mins(10));
    assert!(elapsed < Duration::from_mins(11));

    // 2. Four sequential attempts of ~300 KiB each exceed one MAX_MCP_HTTP_RESPONSE_BYTES (1 MiB) cap.
    let pad = "a".repeat(300 * 1024);
    let make_chunk = |i: usize| {
        format!(
            "id: b-{i}\ndata: {{\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\",\"params\":{{\"p\":\"{pad}\"}}}}\n\n"
        )
    };
    let srv_bytes = MockServer::start(vec![
        modern_discover_resp(),
        Scripted::sse(make_chunk(0)),
        Scripted::sse(make_chunk(1)),
        Scripted::sse(make_chunk(2)),
        Scripted::sse(make_chunk(3)),
    ])
    .await?;
    let cfg_bytes = http_cfg("sse-shared-bytes", srv_bytes.base());
    let byte_err = call_mcp_tool_rich(&transport, &cfg_bytes, None, "stream", &json!({}), None)
        .await
        .err()
        .ok_or("cumulative SSE bytes across resumes must fail closed")?;
    assert_eq!(
        byte_err.detail_code.as_deref(),
        Some("mcp_response_too_large")
    );
    drop(srv_bytes.finish().await);
    Ok(())
}

#[tokio::test]
async fn sse_resume_200_application_json_decodes_and_validates_req_id() -> TestResult {
    let transport = McpHttpTransport::new();
    let dropped_sse =
        "id: evt-9\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n";

    // Matching req_id succeeds.
    let ok_json = json!({
        "jsonrpc": "2.0", "id": 3,
        "result": { "content": [{ "type": "text", "text": "json-resumed" }] }
    });
    let srv_ok = MockServer::start(vec![
        modern_discover_resp(),
        Scripted::sse(dropped_sse),
        Scripted::json(200, &ok_json),
    ])
    .await?;
    let cfg_ok = http_cfg("sse-resume-json-ok", srv_ok.base());
    let out = call_mcp_tool_rich(&transport, &cfg_ok, None, "stream", &json!({}), None).await?;
    assert_eq!(out.text, "json-resumed");
    let seen = srv_ok.finish().await;
    let resumed = seen.get(2).ok_or("missing resumed GET")?;
    assert_eq!(resumed.method, "GET");
    assert_eq!(resumed.header("last-event-id"), Some("evt-9"));

    // Mismatched req_id fails closed with mcp_id_mismatch.
    let bad_json = json!({
        "jsonrpc": "2.0", "id": 999,
        "result": { "content": [{ "type": "text", "text": "wrong" }] }
    });
    let srv_bad = MockServer::start(vec![
        modern_discover_resp(),
        Scripted::sse(dropped_sse),
        Scripted::json(200, &bad_json),
    ])
    .await?;
    let cfg_bad = http_cfg("sse-resume-json-bad-id", srv_bad.base());
    let err = call_mcp_tool_rich(&transport, &cfg_bad, None, "stream", &json!({}), None)
        .await
        .err()
        .ok_or("mismatched req_id on resumed JSON must fail")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_id_mismatch"));
    drop(srv_bad.finish().await);
    Ok(())
}

#[test]
fn vault_bearer_resolution_offloads_off_worker() -> TestResult {
    use std::future::Future;
    use std::pin::Pin;
    use std::sync::{Arc, mpsc};
    use std::task::{Context, Poll, Waker};

    use bistre_crypto::{LocalSecretVault, VaultKey};

    use super::{McpAuth, McpSession};
    use crate::mcp::bearer_vault_key;
    use crate::mcp::mcp_support::CancellationToken;

    let dir = tempdir()?;
    let vault = Arc::new(LocalSecretVault::open(
        dir.path(),
        Some(VaultKey::generate()?),
    )?);
    let transport = McpHttpTransport::new();
    let cfg = http_cfg("vault-offload-srv", "http://127.0.0.1:1");
    vault.put(&bearer_vault_key(&cfg.id), b"tok-v1")?;

    let rt = tokio::runtime::Builder::new_current_thread()
        .max_blocking_threads(1)
        .enable_all()
        .build()?;
    let resolved = rt.block_on(async {
        let (started_tx, started_rx) = mpsc::channel::<()>();
        let (release_tx, release_rx) = mpsc::channel::<()>();
        let blocker = crate::task_spawn::spawn_blocking_erased(move || {
            assert!(started_tx.send(()).is_ok());
            assert!(release_rx.recv_timeout(Duration::from_secs(5)).is_ok());
        });
        started_rx.recv_timeout(Duration::from_secs(5))?;

        let session = McpSession::new(
            &transport,
            &cfg.id,
            http_era_key(&cfg),
            &cfg.url,
            McpAuth::Vault {
                vault: &vault,
                server: &cfg,
            },
            CancellationToken::new(),
        );
        let mut fut = Box::pin(session.resolve_bearer());
        let waker = Waker::noop();
        let mut cx = Context::from_waker(waker);
        let first_poll = Pin::as_mut(&mut fut).poll(&mut cx);
        release_tx.send(())?;
        blocker.await?;
        assert!(
            matches!(first_poll, Poll::Pending),
            "vault bearer resolution completed inline on the async worker"
        );
        Ok::<Option<String>, Box<dyn std::error::Error>>(fut.await)
    })?;
    assert_eq!(resolved.as_deref(), Some("tok-v1"));
    Ok(())
}

#[tokio::test]
async fn vault_bearer_rotation_and_revocation_apply_per_request() -> TestResult {
    use std::sync::Arc;

    use bistre_crypto::{LocalSecretVault, VaultKey};

    use crate::mcp::bearer_vault_key;
    use crate::mcp::client::call_mcp_tool_rich_with_vault;
    use crate::mcp::mcp_support::CancellationToken;

    let dir = tempdir()?;
    let vault = Arc::new(LocalSecretVault::open(
        dir.path(),
        Some(VaultKey::generate()?),
    )?);
    let transport = McpHttpTransport::new();
    let ok_call =
        json!({"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"ok"}]}});
    let srv = MockServer::start(vec![
        modern_discover_resp(),
        Scripted::json(200, &ok_call),
        Scripted::json(200, &ok_call),
        Scripted::json(200, &ok_call),
    ])
    .await?;
    let cfg = http_cfg("vault-rot-srv", srv.base());
    let key = bearer_vault_key(&cfg.id);
    let empty = json!({});
    let make_req = || McpCallRequest {
        tool_name: "ping",
        arguments: &empty,
        data_dir: None,
        cancel: CancellationToken::new(),
    };

    vault.put(&key, b"tok-v1")?;
    assert_eq!(
        call_mcp_tool_rich_with_vault(&transport, &cfg, &vault, &make_req())
            .await?
            .text,
        "ok"
    );
    vault.put(&key, b"tok-v2")?;
    assert_eq!(
        call_mcp_tool_rich_with_vault(&transport, &cfg, &vault, &make_req())
            .await?
            .text,
        "ok"
    );
    vault.delete(&key)?;
    assert_eq!(
        call_mcp_tool_rich_with_vault(&transport, &cfg, &vault, &make_req())
            .await?
            .text,
        "ok"
    );

    let seen = srv.finish().await;
    let auths: Vec<Option<&str>> = seen.iter().map(|r| r.header("authorization")).collect();
    assert_eq!(
        auths,
        vec![
            Some("Bearer tok-v1"),
            Some("Bearer tok-v1"),
            Some("Bearer tok-v2"),
            None,
        ]
    );
    Ok(())
}

struct CapturedHttpReq {
    method: String,
    headers: BTreeMap<String, String>,
    body: Vec<u8>,
}

impl CapturedHttpReq {
    fn header(&self, name: &str) -> Option<&str> {
        self.headers
            .get(&name.to_ascii_lowercase())
            .map(String::as_str)
    }

    fn tool_name(&self) -> Option<String> {
        let Ok(text) = std::str::from_utf8(&self.body) else {
            return None;
        };
        let Ok(val) = serde_json::from_str::<Value>(text) else {
            return None;
        };
        val.pointer("/params/name")
            .and_then(Value::as_str)
            .map(str::to_owned)
    }
}

#[derive(Debug, Clone, PartialEq, Eq)]
struct RecordedDelete {
    session_id: Option<String>,
    authorization: Option<String>,
    body_len: usize,
    has_content_type: bool,
}

async fn read_http_req(sock: &mut tokio::net::TcpStream) -> Option<CapturedHttpReq> {
    use tokio::io::AsyncReadExt;

    let mut raw = Vec::new();
    let mut chunk = [0_u8; 2048];
    let header_end = loop {
        let Ok(n) = sock.read(&mut chunk).await else {
            return None;
        };
        if n == 0 {
            return None;
        }
        if let Some(slice) = chunk.get(..n) {
            raw.extend_from_slice(slice);
        }
        if let Some(pos) = raw.windows(4).position(|w| w == b"\r\n\r\n") {
            break pos + 4;
        }
    };
    let Ok(head) = std::str::from_utf8(raw.get(..header_end)?) else {
        return None;
    };
    let mut lines = head.split("\r\n");
    let method = lines.next()?.split_whitespace().next()?.to_owned();
    let mut headers = BTreeMap::new();
    for line in lines {
        if let Some((k, v)) = line.split_once(':') {
            headers.insert(k.trim().to_ascii_lowercase(), v.trim().to_owned());
        }
    }
    let content_len = match headers.get("content-length").map(|v| v.parse::<usize>()) {
        Some(Ok(n)) => n,
        _ => 0,
    };
    while raw.len() < header_end + content_len {
        let Ok(n) = sock.read(&mut chunk).await else {
            break;
        };
        if n == 0 {
            break;
        }
        if let Some(slice) = chunk.get(..n) {
            raw.extend_from_slice(slice);
        }
    }
    let body = raw
        .get(header_end..header_end.saturating_add(content_len).min(raw.len()))
        .unwrap_or_default()
        .to_vec();
    Some(CapturedHttpReq {
        method,
        headers,
        body,
    })
}

async fn write_http_resp(
    sock: &mut tokio::net::TcpStream,
    status: u16,
    extra_headers: &[(&str, &str)],
    body: &[u8],
) {
    use tokio::io::AsyncWriteExt;

    let mut head = format!(
        "HTTP/1.1 {status} OK\r\nContent-Length: {}\r\nConnection: close\r\n",
        body.len()
    );
    for (k, v) in extra_headers {
        head.push_str(k);
        head.push_str(": ");
        head.push_str(v);
        head.push_str("\r\n");
    }
    head.push_str("\r\n");
    if sock.write_all(head.as_bytes()).await.is_err()
        || (!body.is_empty() && sock.write_all(body).await.is_err())
    {
        return;
    }
    drop(sock.shutdown().await);
}

#[tokio::test]
async fn stale_parallel_call_ok_or_rpc_error_never_overwrites_renewed_session() -> TestResult {
    use std::sync::Arc;
    use tokio::sync::Notify;

    let _shared = crate::mcp::mcp_support::HTTP_ERAS_TEST_LOCK.read().await;
    let transport = McpHttpTransport::new();
    let init_bytes = serde_json::to_vec(
        &json!({"jsonrpc":"2.0","id":1,"result":{"protocolVersion":MCP_PROTOCOL_2025}}),
    )?;
    let ok_bytes = serde_json::to_vec(
        &json!({"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"ok"}]}}),
    )?;
    let rpc_err_bytes = serde_json::to_vec(
        &json!({"jsonrpc":"2.0","id":3,"error":{"code":-32000,"message":"tool failed"}}),
    )?;

    for (label, call_a_body, expect_ok) in [
        ("cas-ok", ok_bytes.clone(), true),
        ("cas-rpc-err", rpc_err_bytes, false),
    ] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let base = format!("http://{}", listener.local_addr()?);
        let call_a_arrived = Arc::new(Notify::new());
        let release_call_a = Arc::new(Notify::new());
        let arrived_s = Arc::clone(&call_a_arrived);
        let release_s = Arc::clone(&release_call_a);
        let init_s = init_bytes.clone();
        let ok_s = ok_bytes.clone();

        let srv = crate::task_spawn::spawn_erased(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let arrived = Arc::clone(&arrived_s);
                let release = Arc::clone(&release_s);
                let init = init_s.clone();
                let ok = ok_s.clone();
                let a_body = call_a_body.clone();
                crate::task_spawn::spawn_erased(async move {
                    let Some(req) = read_http_req(&mut sock).await else {
                        return;
                    };
                    let tool = req.tool_name();
                    match (
                        req.header("mcp-method"),
                        tool.as_deref(),
                        req.header("mcp-session-id"),
                    ) {
                        (Some("tools/call"), Some("call_a"), Some("S1")) => {
                            arrived.notify_one();
                            release.notified().await;
                            write_http_resp(
                                &mut sock,
                                200,
                                &[("Content-Type", "application/json")],
                                &a_body,
                            )
                            .await;
                        }
                        (Some("tools/call"), Some("call_b"), Some("S1")) => {
                            write_http_resp(&mut sock, 404, &[], b"").await;
                        }
                        (Some("initialize"), _, _) => {
                            write_http_resp(
                                &mut sock,
                                200,
                                &[
                                    ("Content-Type", "application/json"),
                                    ("Mcp-Session-Id", "S2"),
                                ],
                                &init,
                            )
                            .await;
                        }
                        (Some("notifications/initialized"), _, _) => {
                            write_http_resp(&mut sock, 202, &[], b"").await;
                        }
                        (Some("tools/call"), Some("call_b"), Some("S2")) => {
                            write_http_resp(
                                &mut sock,
                                200,
                                &[("Content-Type", "application/json")],
                                &ok,
                            )
                            .await;
                        }
                        _ => write_http_resp(&mut sock, 500, &[], b"").await,
                    }
                });
            }
        });

        let cfg = http_cfg(label, &base);
        let era_key = http_era_key(&cfg);
        let s1 = HttpEra::Legacy {
            session_id: Some("S1".to_owned()),
            protocol_version: MCP_PROTOCOL_2025.to_owned(),
        };
        let s2 = HttpEra::Legacy {
            session_id: Some("S2".to_owned()),
            protocol_version: MCP_PROTOCOL_2025.to_owned(),
        };
        install_http_era(&era_key, &cfg.id, s1);

        let t_a = transport.clone();
        let cfg_a = cfg.clone();
        let call_a = crate::task_spawn::spawn_erased_value(async move {
            call_mcp_tool_rich(&t_a, &cfg_a, None, "call_a", &json!({}), None).await
        });
        call_a_arrived.notified().await;

        let out_b = call_mcp_tool_rich(&transport, &cfg, None, "call_b", &json!({}), None).await?;
        assert_eq!(out_b.text, "ok");
        assert_eq!(cached_http_era(&era_key), Some(s2.clone()));

        release_call_a.notify_one();
        let res_a = call_a.await?;
        assert_eq!(res_a.is_ok(), expect_ok);
        assert_eq!(cached_http_era(&era_key), Some(s2));
        srv.abort();
    }
    Ok(())
}

#[tokio::test]
async fn stale_parallel_call_error_never_evicts_or_deletes_renewed_session() -> TestResult {
    use std::sync::{Arc, Mutex};
    use tokio::sync::Notify;

    let _shared = crate::mcp::mcp_support::HTTP_ERAS_TEST_LOCK.read().await;
    let transport = McpHttpTransport::new();
    let init_bytes = serde_json::to_vec(
        &json!({"jsonrpc":"2.0","id":1,"result":{"protocolVersion":MCP_PROTOCOL_2025}}),
    )?;
    let ok_bytes = serde_json::to_vec(
        &json!({"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"ok"}]}}),
    )?;
    let dropped_sse =
        b"id: evt-1\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\n\n";

    for (label, use_sse_expire) in [("cas-http-500", false), ("cas-sse-404", true)] {
        let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
        let base = format!("http://{}", listener.local_addr()?);
        let call_a_arrived = Arc::new(Notify::new());
        let release_call_a = Arc::new(Notify::new());
        let deletes: Arc<Mutex<Vec<Option<String>>>> = Arc::new(Mutex::new(Vec::new()));
        let arrived_s = Arc::clone(&call_a_arrived);
        let release_s = Arc::clone(&release_call_a);
        let deletes_s = Arc::clone(&deletes);
        let init_s = init_bytes.clone();
        let ok_s = ok_bytes.clone();

        let srv = crate::task_spawn::spawn_erased(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let arrived = Arc::clone(&arrived_s);
                let release = Arc::clone(&release_s);
                let dels = Arc::clone(&deletes_s);
                let init = init_s.clone();
                let ok = ok_s.clone();
                crate::task_spawn::spawn_erased(async move {
                    let Some(req) = read_http_req(&mut sock).await else {
                        return;
                    };
                    if req.method == "DELETE" {
                        bistre_protocol::lock_or_recover(&dels, "test_deletes")
                            .push(req.header("mcp-session-id").map(str::to_owned));
                        write_http_resp(&mut sock, 204, &[], b"").await;
                        return;
                    }
                    if req.method == "GET" {
                        write_http_resp(&mut sock, 404, &[], b"").await;
                        return;
                    }
                    let tool = req.tool_name();
                    match (
                        req.header("mcp-method"),
                        tool.as_deref(),
                        req.header("mcp-session-id"),
                    ) {
                        (Some("tools/call"), Some("call_a"), Some("S1")) => {
                            arrived.notify_one();
                            release.notified().await;
                            if use_sse_expire {
                                write_http_resp(
                                    &mut sock,
                                    200,
                                    &[("Content-Type", "text/event-stream")],
                                    dropped_sse,
                                )
                                .await;
                            } else {
                                write_http_resp(&mut sock, 500, &[], b"boom").await;
                            }
                        }
                        (Some("tools/call"), Some("call_b"), Some("S1")) => {
                            write_http_resp(&mut sock, 404, &[], b"").await;
                        }
                        (Some("initialize"), _, _) => {
                            write_http_resp(
                                &mut sock,
                                200,
                                &[
                                    ("Content-Type", "application/json"),
                                    ("Mcp-Session-Id", "S2"),
                                ],
                                &init,
                            )
                            .await;
                        }
                        (Some("notifications/initialized"), _, _) => {
                            write_http_resp(&mut sock, 202, &[], b"").await;
                        }
                        (Some("tools/call"), Some("call_b"), Some("S2")) => {
                            write_http_resp(
                                &mut sock,
                                200,
                                &[("Content-Type", "application/json")],
                                &ok,
                            )
                            .await;
                        }
                        _ => write_http_resp(&mut sock, 500, &[], b"").await,
                    }
                });
            }
        });

        let cfg = http_cfg(label, &base);
        let era_key = http_era_key(&cfg);
        let s1 = HttpEra::Legacy {
            session_id: Some("S1".to_owned()),
            protocol_version: MCP_PROTOCOL_2025.to_owned(),
        };
        let s2 = HttpEra::Legacy {
            session_id: Some("S2".to_owned()),
            protocol_version: MCP_PROTOCOL_2025.to_owned(),
        };
        install_http_era(&era_key, &cfg.id, s1);

        let t_a = transport.clone();
        let cfg_a = cfg.clone();
        let call_a = crate::task_spawn::spawn_erased_value(async move {
            call_mcp_tool_rich(&t_a, &cfg_a, None, "call_a", &json!({}), None).await
        });
        call_a_arrived.notified().await;

        let out_b = call_mcp_tool_rich(&transport, &cfg, None, "call_b", &json!({}), None).await?;
        assert_eq!(out_b.text, "ok");

        release_call_a.notify_one();
        assert!(call_a.await?.is_err());
        assert_eq!(cached_http_era(&era_key), Some(s2));
        let recorded = bistre_protocol::lock_or_recover(&deletes, "test_deletes").clone();
        assert!(
            recorded.is_empty(),
            "stale error must not send DELETE: {recorded:?}"
        );
        srv.abort();
    }
    Ok(())
}

#[tokio::test]
async fn concurrent_discovery_serializes_initialize_and_deletes_superseded_session() -> TestResult {
    use std::sync::atomic::{AtomicUsize, Ordering};
    use std::sync::{Arc, Mutex};

    let _shared = crate::mcp::mcp_support::HTTP_ERAS_TEST_LOCK.read().await;
    let transport = McpHttpTransport::new();
    let init_bytes = serde_json::to_vec(
        &json!({"jsonrpc":"2.0","id":1,"result":{"protocolVersion":MCP_PROTOCOL_2025}}),
    )?;
    let list_bytes =
        serde_json::to_vec(&json!({"jsonrpc":"2.0","id":2,"result":{"tools":[{"name":"alpha"}]}}))?;
    let ok_bytes = serde_json::to_vec(
        &json!({"jsonrpc":"2.0","id":3,"result":{"content":[{"type":"text","text":"ok"}]}}),
    )?;

    let listener = tokio::net::TcpListener::bind("127.0.0.1:0").await?;
    let base = format!("http://{}", listener.local_addr()?);
    let in_flight_init = Arc::new(AtomicUsize::new(0));
    let max_concurrent_init = Arc::new(AtomicUsize::new(0));
    let init_seq = Arc::new(AtomicUsize::new(0));
    let deletes: Arc<Mutex<Vec<RecordedDelete>>> = Arc::new(Mutex::new(Vec::new()));

    let in_flight_s = Arc::clone(&in_flight_init);
    let max_init_s = Arc::clone(&max_concurrent_init);
    let seq_s = Arc::clone(&init_seq);
    let deletes_s = Arc::clone(&deletes);
    let srv = crate::task_spawn::spawn_erased(async move {
        while let Ok((mut sock, _)) = listener.accept().await {
            let in_flight = Arc::clone(&in_flight_s);
            let max_init = Arc::clone(&max_init_s);
            let seq = Arc::clone(&seq_s);
            let dels = Arc::clone(&deletes_s);
            let init = init_bytes.clone();
            let list = list_bytes.clone();
            let ok = ok_bytes.clone();
            crate::task_spawn::spawn_erased(async move {
                let Some(req) = read_http_req(&mut sock).await else {
                    return;
                };
                if req.method == "DELETE" {
                    bistre_protocol::lock_or_recover(&dels, "test_deletes").push(RecordedDelete {
                        session_id: req.header("mcp-session-id").map(str::to_owned),
                        authorization: req.header("authorization").map(str::to_owned),
                        body_len: req.body.len(),
                        has_content_type: req.header("content-type").is_some(),
                    });
                    write_http_resp(&mut sock, 204, &[], b"").await;
                    return;
                }
                match req.header("mcp-method") {
                    Some("server/discover") => write_http_resp(&mut sock, 404, &[], b"").await,
                    Some("initialize") => {
                        let active = in_flight.fetch_add(1, Ordering::SeqCst) + 1;
                        max_init.fetch_max(active, Ordering::SeqCst);
                        for _ in 0..8 {
                            tokio::task::yield_now().await;
                        }
                        let id = seq.fetch_add(1, Ordering::SeqCst) + 1;
                        let sid = format!("S{id}");
                        in_flight.fetch_sub(1, Ordering::SeqCst);
                        write_http_resp(
                            &mut sock,
                            200,
                            &[
                                ("Content-Type", "application/json"),
                                ("Mcp-Session-Id", &sid),
                            ],
                            &init,
                        )
                        .await;
                    }
                    Some("notifications/initialized") => {
                        write_http_resp(&mut sock, 202, &[], b"").await;
                    }
                    Some("tools/list") => {
                        write_http_resp(
                            &mut sock,
                            200,
                            &[("Content-Type", "application/json")],
                            &list,
                        )
                        .await;
                    }
                    Some("tools/call") => {
                        write_http_resp(
                            &mut sock,
                            200,
                            &[("Content-Type", "application/json")],
                            &ok,
                        )
                        .await;
                    }
                    _ => write_http_resp(&mut sock, 500, &[], b"").await,
                }
            });
        }
    });

    let cfg = http_cfg("disc-serial", &base);
    let era_key = http_era_key(&cfg);
    let empty_args = json!({});
    let (disc1, call1) = tokio::join!(
        discover_http_mcp_server_with_auth(&transport, &cfg, Some("tok-disc")),
        call_mcp_tool_rich(
            &transport,
            &cfg,
            Some("tok-disc"),
            "alpha",
            &empty_args,
            None
        ),
    );
    assert_eq!(disc1?.tools.len(), 1);
    assert_eq!(call1?.text, "ok");
    assert_eq!(max_concurrent_init.load(Ordering::SeqCst), 1);

    // A second discovery opens a fresh session and sends a bodiless DELETE for the superseded one.
    let before = cached_http_era(&era_key);
    let disc2 = discover_http_mcp_server_with_auth(&transport, &cfg, Some("tok-disc")).await?;
    assert_eq!(disc2.tools.len(), 1);
    assert_eq!(max_concurrent_init.load(Ordering::SeqCst), 1);
    let after = cached_http_era(&era_key);
    assert_ne!(after, before);

    let recorded = bistre_protocol::lock_or_recover(&deletes, "test_deletes").clone();
    let expected_sid = match before {
        Some(HttpEra::Legacy { session_id, .. }) => session_id,
        _ => None,
    };
    assert_eq!(
        recorded,
        vec![RecordedDelete {
            session_id: expected_sid,
            authorization: Some("Bearer tok-disc".to_owned()),
            body_len: 0,
            has_content_type: false,
        }]
    );
    srv.abort();
    Ok(())
}

#[test]
fn session_id_validation_rejects_control_chars_whitespace_and_oversized_values() {
    assert!(super::is_valid_session_id("sess-123_abc.XYZ"));
    assert!(!super::is_valid_session_id(""));
    assert!(!super::is_valid_session_id("   "));
    assert!(!super::is_valid_session_id("bad id"));
    assert!(!super::is_valid_session_id("bad\r\nid"));
    assert!(!super::is_valid_session_id("bad\x7fid"));
    assert!(super::is_valid_session_id(&"a".repeat(256)));
    assert!(!super::is_valid_session_id(&"a".repeat(257)));
}

#[test]
fn http_rpc_budget_enforces_method_timeout_bounds() {
    let probe = super::HttpRpcBudget::for_method("server/discover");
    let init = super::HttpRpcBudget::for_method("initialize");
    let list = super::HttpRpcBudget::for_method("tools/list");
    let call = super::HttpRpcBudget::for_method("tools/call");
    assert_eq!(probe.header_timeout, super::MCP_DISCOVER_PROBE_TIMEOUT);
    assert_eq!(init.header_timeout, super::MCP_CONTROL_TIMEOUT);
    assert_eq!(list.body_timeout, super::MCP_CONTROL_TIMEOUT);
    assert_eq!(call.header_timeout, super::MCP_CALL_TIMEOUT);
    assert!(probe.header_timeout < init.header_timeout);
    assert!(init.header_timeout <= call.header_timeout);
}

#[test]
fn jsonrpc_response_rejects_malformed_json_and_propagates_protocol_errors()
-> Result<(), Box<dyn std::error::Error>> {
    let bad = super::JsonRpcResponse::from_json_str("{not-json");
    assert_eq!(
        bad.err().and_then(|e| e.detail_code).as_deref(),
        Some("mcp_json")
    );

    let ok_resp = super::JsonRpcResponse::from_json_str(r#"{"jsonrpc":"2.0","id":7,"result":{}}"#)?;
    assert!(ok_resp.matches_id(7));
    assert!(!ok_resp.matches_id(8));

    let err_resp = super::JsonRpcResponse::from_json_str(
        r#"{"jsonrpc":"2.0","id":7,"error":{"code":-32601,"message":"missing"}}"#,
    )?;
    let err = err_resp
        .into_result()
        .err()
        .ok_or("error envelope must fail")?;
    assert_eq!(
        err.detail_code.as_deref(),
        Some("mcp_rpc_error_-32601;reason=missing")
    );

    let malformed_err =
        super::JsonRpcResponse::from_json_str(r#"{"jsonrpc":"2.0","id":7,"error":"oops"}"#)?;
    let fallback = malformed_err
        .into_result()
        .err()
        .ok_or("malformed error envelope must fail closed")?;
    assert_eq!(
        fallback.detail_code.as_deref(),
        Some("mcp_rpc_error_-32000")
    );
    Ok(())
}
