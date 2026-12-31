//! Stdio MCP sessions against a real child process: this test binary re-runs itself as a small
//! MCP server (`mock_stdio_server_entry`, active only when its marker argument is present), so
//! the tests need no interpreter or extra binary on any platform.

use std::io::{BufRead as _, Write as _};
use std::path::Path;
use std::time::Duration;

use serde_json::{Value, json};

use crate::mcp::McpServerConfig;
use crate::mcp_stdio::{
    call_stdio_mcp_tool, close_stdio_session, discover_stdio_mcp_server, reset_stdio_restart_budget,
};

type TestResult = Result<(), Box<dyn std::error::Error>>;

const MARKER: &str = "bistre-mcp-mock-server";

fn run_mock_huge(
    out: &mut std::io::StdoutLock<'_>,
    note: &impl Fn(&str) -> std::io::Result<()>,
) -> std::io::Result<()> {
    note("beat")?;
    let chunk = "a".repeat(64 * 1024);
    for _ in 0..40 {
        write!(out, "{chunk}")?;
    }
    out.flush()?;
    for _ in 0..600 {
        note("beat")?;
        #[expect(
            clippy::disallowed_methods,
            reason = "The mock server is its own synchronous child process; nothing async runs on this thread."
        )]
        std::thread::sleep(Duration::from_millis(50));
    }
    Ok(())
}

/// The mock server. libtest prints its own banner to stdout first, which also exercises the
/// non-JSON stdout quarantine.
#[test]
fn mock_stdio_server_entry() -> std::io::Result<()> {
    let args: Vec<String> = std::env::args_os()
        .map(|a| a.to_string_lossy().into_owned())
        .collect();
    if !args.iter().any(|a| a == MARKER) {
        return Ok(());
    }
    let heartbeat = args
        .iter()
        .find_map(|a| a.strip_prefix("heartbeat="))
        .map(std::path::PathBuf::from);
    let modern = args.iter().any(|a| a == "modern");
    // A `2025-03-26` server answers `initialize` with its own version, not the client's.
    let march_2025 = args.iter().any(|a| a == "v2025-03-26");
    let hang_ping = args.iter().any(|a| a == "hang_ping");
    let ignore_eof = args.iter().any(|a| a == "ignore_eof");
    let mut task_polls = 0_u32;
    let mut held_id: Option<Value> = None;
    let note = |text: &str| -> std::io::Result<()> {
        if let Some(path) = heartbeat.as_deref() {
            let mut f = std::fs::OpenOptions::new()
                .create(true)
                .append(true)
                .open(path)?;
            writeln!(f, "{text}")?;
        }
        Ok(())
    };
    let stdin = std::io::stdin();
    let mut lines = stdin.lock().lines();
    let mut out = std::io::stdout().lock();
    while let Some(line) = lines.next() {
        let Ok(msg) = serde_json::from_str::<Value>(&line?) else {
            continue;
        };
        let id = msg.get("id").cloned().unwrap_or(Value::Null);
        let reply = |result: Value| json!({ "jsonrpc": "2.0", "id": id, "result": result });
        match msg.get("method").and_then(Value::as_str) {
            Some("server/discover") if modern => {
                let found = json!({ "resultType": "complete", "supportedVersions": ["2026-07-28"], "capabilities": { "tools": {} } });
                writeln!(out, "{}", reply(found))?;
            }
            Some("subscriptions/listen") if modern => {
                let [ack, change] = listen_notices(&id);
                writeln!(out, "{ack}\n{change}")?;
            }
            Some("tasks/get") if modern => {
                task_polls += 1;
                writeln!(out, "{}", reply(task_poll(task_polls)))?;
            }
            Some("initialize") if !modern => {
                writeln!(out, "{}", reply(initialize_answer(march_2025, &msg)))?;
            }
            Some("initialize" | "server/discover") => {
                if msg.get("method").and_then(Value::as_str) == Some("server/discover") {
                    note("discover")?;
                }
                writeln!(
                    out,
                    "{}",
                    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": -32601, "message": "Method not found" } })
                )?;
            }
            Some("ping") if !hang_ping => {
                note("ping")?;
                writeln!(out, "{}", reply(json!({})))?;
            }
            Some("tools/list") => writeln!(out, "{}", reply(tools_page(&msg)))?,
            Some("tools/call") => match msg.pointer("/params/name").and_then(Value::as_str) {
                Some("hold") => {
                    held_id = Some(id);
                    note("held")?;
                }
                Some(name) if instant_result(name, &msg).is_some() => {
                    let result = instant_result(name, &msg).unwrap_or(Value::Null);
                    writeln!(out, "{}", reply(result))?;
                    if let Some(hid) = held_id.take() {
                        writeln!(
                            out,
                            "{}",
                            json!({ "jsonrpc": "2.0", "id": hid, "result": { "content": [{ "type": "text", "text": "released" }] } })
                        )?;
                    }
                }
                Some("server_requests") => {
                    // A server request that reuses the client's id, then a ping.
                    writeln!(
                        out,
                        "{}",
                        json!({ "jsonrpc": "2.0", "id": id, "method": "roots/list" })
                    )?;
                    writeln!(
                        out,
                        "{}",
                        json!({ "jsonrpc": "2.0", "id": "p1", "method": "ping" })
                    )?;
                    out.flush()?;
                    let mut answers = Vec::new();
                    for _ in 0..2 {
                        if let Some(answer) = lines.next() {
                            answers.push(answer?);
                        }
                    }
                    let text = answers.join("\n");
                    writeln!(
                        out,
                        "{}",
                        reply(json!({ "content": [{ "type": "text", "text": text }] }))
                    )?;
                }
                Some("huge") => run_mock_huge(&mut out, &note)?,
                Some("slow") => {
                    // Never answers; records the cancel notice it gets instead.
                    note("slow_started")?;
                    for next in lines.by_ref() {
                        let next: Value = serde_json::from_str(&next?).unwrap_or(Value::Null);
                        if next.get("method").and_then(Value::as_str)
                            == Some("notifications/cancelled")
                        {
                            let req_id = next.pointer("/params/requestId").unwrap_or(&Value::Null);
                            note(&format!("cancelled {req_id}"))?;
                            break;
                        }
                    }
                }
                Some("die") => return Ok(()),
                Some("die_once") => {
                    note("die_once")?;
                    if let Some(flag) = heartbeat.as_deref().map(|p| p.with_extension("died"))
                        && std::fs::metadata(&flag).is_err()
                    {
                        let mut f = std::fs::File::create(&flag)?;
                        f.write_all(b"1")?;
                        return Ok(());
                    }
                    writeln!(
                        out,
                        "{}",
                        reply(
                            json!({ "content": [{ "type": "text", "text": "ok-after-restart" }] })
                        )
                    )?;
                }
                _ => writeln!(
                    out,
                    "{}",
                    json!({ "jsonrpc": "2.0", "id": id, "error": { "code": -32602, "message": "Unknown tool" } })
                )?,
            },
            _ => {}
        }
        out.flush()?;
    }
    if ignore_eof {
        note("eof_ignored")?;
        for _ in 0..400 {
            #[expect(
                clippy::disallowed_methods,
                reason = "The mock server is its own synchronous child process; nothing async runs on this thread."
            )]
            std::thread::sleep(Duration::from_millis(50));
        }
    }
    note("eof")
}

/// A `tools/list` page: two pages, the first naming the second with `nextCursor`.
fn tools_page(msg: &Value) -> Value {
    if msg.pointer("/params/cursor").and_then(Value::as_str) == Some("p2") {
        json!({ "tools": [{ "name": "echo", "inputSchema": { "type": "object" } }] })
    } else {
        json!({ "tools": [{ "name": "pid", "inputSchema": { "type": "object" } }], "nextCursor": "p2" })
    }
}

/// The `initialize` answer: the client's version, or a `2025-03-26` server's own.
fn initialize_answer(march_2025: bool, msg: &Value) -> Value {
    let ver = if march_2025 {
        json!("2025-03-26")
    } else {
        msg.pointer("/params/protocolVersion")
            .cloned()
            .unwrap_or(Value::Null)
    };
    json!({ "protocolVersion": ver })
}

/// The task `long` started: working on the first poll, done on the second.
fn task_poll(polls: u32) -> Value {
    if polls < 2 {
        json!({ "resultType": "complete", "taskId": "job-1", "status": "working", "pollIntervalMs": 250 })
    } else {
        json!({ "resultType": "complete", "taskId": "job-1", "status": "completed",
            "result": { "content": [{ "type": "text", "text": "long done" }] } })
    }
}

/// The answer to `subscriptions/listen` with request `id`: the acknowledgement, then at once a
/// tool list change on that subscription.
fn listen_notices(id: &Value) -> [Value; 2] {
    let meta = json!({ "io.modelcontextprotocol/subscriptionId": id });
    [
        json!({ "jsonrpc": "2.0", "method": "notifications/subscriptions/acknowledged",
            "params": { "_meta": meta, "notifications": { "toolsListChanged": true } } }),
        json!({ "jsonrpc": "2.0", "method": "notifications/tools/list_changed", "params": { "_meta": meta } }),
    ]
}

/// The mock tools that answer at once: `pid` (the process id), `meta` (the protocol version in
/// the request's `_meta`, or `none`), and `needs_input` (an interim `input_required` result).
fn instant_result(name: &str, msg: &Value) -> Option<Value> {
    let text = |t: String| json!({ "content": [{ "type": "text", "text": t }] });
    match name {
        "pid" => Some(text(std::process::id().to_string())),
        "env_echo" => Some(text(format!(
            "secret={} preload={}",
            std::env::var_os("TEST_MCP_SECRET")
                .map_or_else(String::new, |v| v.to_string_lossy().into_owned()),
            std::env::var_os("LD_PRELOAD")
                .map_or_else(String::new, |v| v.to_string_lossy().into_owned()),
        ))),
        "meta" => Some(text(
            msg.pointer("/params/_meta/io.modelcontextprotocol~1protocolVersion")
                .and_then(Value::as_str)
                .unwrap_or("none")
                .to_owned(),
        )),
        // A long tool answers with a task handle, but only to a client that declared tasks.
        "long" if msg
            .pointer("/params/_meta/io.modelcontextprotocol~1clientCapabilities/extensions/io.modelcontextprotocol~1tasks")
            .is_some() =>
        {
            Some(json!({ "resultType": "task", "taskId": "job-1", "status": "working", "pollIntervalMs": 250 }))
        }
        "needs_input" => Some(
            json!({ "resultType": "input_required", "inputRequests": { "q": { "method": "elicitation/create" } } }),
        ),
        _ => None,
    }
}

/// Closes the test's session when the test ends (pass or fail), so its child pipes let the
/// test runtime shut down. Also protects the session from unrelated `close_all_stdio_sessions`
/// calls running concurrently in the same `cargo test` process.
struct SessionGuard(String);

impl SessionGuard {
    fn new(server_id: String) -> Self {
        super::protect_test_stdio_session(&server_id);
        Self(server_id)
    }
}

impl Drop for SessionGuard {
    fn drop(&mut self) {
        super::unprotect_test_stdio_session(&self.0);
        close_stdio_session(&self.0);
    }
}

fn mock_server(id: &str, heartbeat: Option<&Path>) -> Result<McpServerConfig, std::io::Error> {
    mock_server_era(id, heartbeat, false)
}

fn mock_server_era(
    id: &str,
    heartbeat: Option<&Path>,
    modern: bool,
) -> Result<McpServerConfig, std::io::Error> {
    let exe = std::env::current_exe()?;
    let mut args = vec![
        "mcp::mcp_stdio::mcp_stdio_tests::mock_stdio_server_entry".to_owned(),
        "--exact".to_owned(),
        "--nocapture".to_owned(),
        MARKER.to_owned(),
    ];
    if let Some(path) = heartbeat {
        args.push(format!("heartbeat={}", path.display()));
    }
    if modern {
        args.push("modern".to_owned());
    }
    reset_stdio_restart_budget(id);
    Ok(McpServerConfig {
        id: id.to_owned(),
        name: id.to_owned(),
        transport: "stdio".to_owned(),
        command: exe.display().to_string(),
        args,
        url: String::new(),
        enabled: true,
        env: std::collections::BTreeMap::new(),
        env_secret_keys: Vec::new(),
        auth_mode: String::new(),
    })
}

async fn pid_of(server: &McpServerConfig) -> Result<String, Box<dyn std::error::Error>> {
    Ok(call_stdio_mcp_tool(server, "pid", &json!({}), None)
        .await?
        .text)
}

/// Calls share one long-lived process, so the restart budget (3 starts / 10 min) is never
/// spent by ordinary use. The old code spawned one process per call (the 4th call failed).
/// Discovery follows `nextCursor` to the last page, over the one session.
#[tokio::test]
async fn discovery_reads_every_tools_page() -> Result<(), Box<dyn std::error::Error>> {
    let server = mock_server("paged-tools", None)?;
    let _session = SessionGuard::new(server.id.clone());
    let report = discover_stdio_mcp_server(&server).await?;
    let names: Vec<&str> = report.tools.iter().map(|t| t.name.as_str()).collect();
    assert_eq!(names, ["echo", "pid"]);
    Ok(())
}

#[tokio::test]
async fn calls_share_one_session_per_server() -> Result<(), Box<dyn std::error::Error>> {
    let server = mock_server("r15-session", None)?;
    let _session = SessionGuard::new(server.id.clone());
    let first = pid_of(&server).await?;
    for _ in 0..5 {
        assert_eq!(pid_of(&server).await?, first);
    }
    Ok(())
}

/// Requests from the server are answered by method (ping -> `{}`, anything not
/// negotiated -> -32601), and one reusing our id is never taken as our response.
#[tokio::test]
async fn server_requests_are_answered_not_taken_as_responses() -> TestResult {
    let server = mock_server("r43-requests", None)?;
    let _session = SessionGuard::new(server.id.clone());
    let out = call_stdio_mcp_tool(&server, "server_requests", &json!({}), None).await?;
    let answers: Vec<Value> = out
        .text
        .lines()
        .filter_map(|l| {
            let Ok(v) = serde_json::from_str(l) else {
                return None;
            };
            Some(v)
        })
        .collect();
    let [first, second] = answers.as_slice() else {
        return Err(format!("expected 2 answers: {}", out.text).into());
    };
    assert_eq!(
        first.pointer("/error/code").and_then(Value::as_i64),
        Some(-32601)
    );
    assert_eq!(second.get("id").and_then(Value::as_str), Some("p1"));
    assert_eq!(second.get("result"), Some(&json!({})));
    Ok(())
}

/// The failed-session reconnect: an endless line fails the call
/// quickly instead of growing memory, the broken child is killed (its heartbeat stops), and
/// the next call starts a fresh process.
#[tokio::test]
async fn a_broken_session_is_killed_replaced() -> TestResult {
    let dir = tempfile::tempdir()?;
    let beat = dir.path().join("beat.txt");
    let server = mock_server("r16-reconnect", Some(&beat))?;
    let _session = SessionGuard::new(server.id.clone());
    let before = pid_of(&server).await?;
    let started = std::time::Instant::now();
    let res = call_stdio_mcp_tool(&server, "huge", &json!({}), None).await;
    let err = res.err().ok_or("an endless line must fail")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_stdio_line_too_long"));
    assert!(started.elapsed() < Duration::from_secs(20));
    assert!(
        wait_for_note(&beat, "beat").await.is_some(),
        "the mock server must have written its heartbeat"
    );
    let broken_pid: u32 = before.trim().parse()?;
    assert!(
        crate::tests::test_support::wait_for_process_exit(broken_pid, Duration::from_secs(5)).await,
        "the broken child must exit after line-too-long teardown"
    );
    let after = pid_of(&server).await?;
    assert_ne!(before, after, "a new process replaced the broken one");
    Ok(())
}

/// A server that exits mid-call fails that call (never resent) and the next call reconnects.
#[tokio::test]
async fn a_crashed_server_is_restarted_for_the_next_call() -> TestResult {
    let server = mock_server("crash-restart", None)?;
    let _session = SessionGuard::new(server.id.clone());
    let before = pid_of(&server).await?;
    let res = call_stdio_mcp_tool(&server, "die", &json!({}), None).await;
    let err = res.err().ok_or("a crashed call fails")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_stdio_eof"));
    assert_ne!(pid_of(&server).await?, before);
    Ok(())
}

/// Waits up to 10 s for `path` to hold a line starting with `prefix`.
async fn wait_for_note(path: &Path, prefix: &str) -> Option<String> {
    for _ in 0..100 {
        if let Ok(text) = bistre_protocol::read_bounded_to_string(path, 16 * 1024 * 1024)
            && let Some(line) = text.lines().find(|l| l.starts_with(prefix))
        {
            return Some(line.to_owned());
        }
        tokio::time::sleep(Duration::from_millis(100)).await;
    }
    None
}

/// A `2026-07-28` server has no `initialize` (this one rejects it): the client probes with
/// `server/discover` and then sends the version in every request's `_meta`.
#[tokio::test]
async fn a_modern_server_gets_meta_on_every_request_no_handshake() -> TestResult {
    let server = mock_server_era("modern-meta", None, true)?;
    let _session = SessionGuard::new(server.id.clone());
    let out = call_stdio_mcp_tool(&server, "meta", &json!({}), None).await?;
    assert_eq!(out.text, "2026-07-28");
    Ok(())
}

/// A modern session opens `subscriptions/listen`, and a tool list change notice that arrives
/// among the answers marks the server's list for relisting.
#[tokio::test]
async fn a_modern_session_listens_for_tool_list_changes() -> TestResult {
    let server = mock_server_era("modern-listen", None, true)?;
    let _session = SessionGuard::new(server.id.clone());
    call_stdio_mcp_tool(&server, "pid", &json!({}), None).await?;
    assert!(crate::mcp_refresh::list_changed("modern-listen"));
    Ok(())
}

/// A legacy server answers the probe with an error and gets `initialize`, then plain requests.
#[tokio::test]
async fn a_legacy_server_falls_back_to_initialize() -> TestResult {
    let server = mock_server("legacy-meta", None)?;
    let _session = SessionGuard::new(server.id.clone());
    let out = call_stdio_mcp_tool(&server, "meta", &json!({}), None).await?;
    assert_eq!(out.text, "none");
    Ok(())
}

/// A modern server may answer a long call with a task: Bistre declares the tasks extension,
/// polls `tasks/get`, and reads the finished task's result as the tool's answer.
#[tokio::test]
async fn a_task_handle_is_polled_until_the_tool_finishes() -> TestResult {
    let server = mock_server_era("tasks", None, true)?;
    let _session = SessionGuard::new(server.id.clone());
    let out = call_stdio_mcp_tool(&server, "long", &json!({}), None).await?;
    assert_eq!(out.text, "long done");
    Ok(())
}

/// A `2025-03-26` server negotiates its own older version and still serves tools.
#[tokio::test]
async fn a_2025_03_26_server_is_used_at_its_own_version() -> TestResult {
    let mut server = mock_server("march-2025", None)?;
    server.args.push("v2025-03-26".to_owned());
    let _session = SessionGuard::new(server.id.clone());
    let report = discover_stdio_mcp_server(&server).await?;
    assert_eq!(report.negotiated_protocol, "2025-03-26");
    let out = call_stdio_mcp_tool(&server, "meta", &json!({}), None).await?;
    assert_eq!(out.text, "none", "no modern _meta on an older session");
    Ok(())
}

/// An interim `input_required` result fails closed: it is never read as the tool's answer.
#[tokio::test]
async fn an_input_required_result_fails_closed() -> TestResult {
    let server = mock_server_era("needs-input", None, true)?;
    let _session = SessionGuard::new(server.id.clone());
    let res = call_stdio_mcp_tool(&server, "needs_input", &json!({}), None).await;
    let err = res.err().ok_or("an interim result is not a tool result")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_input_required"));
    Ok(())
}

/// A caller that stops waiting tells the server with `notifications/cancelled`.
#[tokio::test]
async fn a_dropped_call_sends_cancelled_to_the_server() -> TestResult {
    let dir = tempfile::tempdir()?;
    let notes = dir.path().join("notes.txt");
    let server = mock_server("cancel-on-drop", Some(&notes))?;
    let _session = SessionGuard::new(server.id.clone());
    let args = json!({});
    let pending = call_stdio_mcp_tool(&server, "slow", &args, None);
    let waited = tokio::time::timeout(Duration::from_millis(1500), pending).await;
    assert!(waited.is_err(), "the slow tool never answers");
    assert!(wait_for_note(&notes, "cancelled ").await.is_some());
    Ok(())
}

/// Closing a session closes the server's stdin and lets it exit on its own before any kill.
#[tokio::test]
async fn closing_a_session_lets_the_server_exit_on_its_own() -> TestResult {
    let dir = tempfile::tempdir()?;
    let notes = dir.path().join("notes.txt");
    let server = mock_server("graceful-close", Some(&notes))?;
    let _session = SessionGuard::new(server.id.clone());
    pid_of(&server).await?;
    close_stdio_session(&server.id);
    assert!(wait_for_note(&notes, "eof").await.is_some());
    Ok(())
}

#[tokio::test]
async fn concurrent_calls_demux_without_blocking_cancel_preserves_framing() -> TestResult {
    let dir = tempfile::tempdir()?;
    let notes = dir.path().join("notes.txt");
    let server = mock_server("demux-cancel", Some(&notes))?;
    let _session = SessionGuard::new(server.id.clone());
    let first_pid = pid_of(&server).await?;
    let empty_args = json!({});
    let hold_fut = call_stdio_mcp_tool(&server, "hold", &empty_args, None);
    let pid_fut = async {
        assert!(
            wait_for_note(&notes, "held").await.is_some(),
            "hold call must reach the mock server before concurrent pid call"
        );
        call_stdio_mcp_tool(&server, "pid", &json!({}), None).await
    };
    let (held, concurrent_pid) = tokio::time::timeout(Duration::from_secs(5), async {
        tokio::join!(hold_fut, pid_fut)
    })
    .await?;
    assert_eq!(concurrent_pid?.text, first_pid);
    assert_eq!(held?.text, "released");

    let cancelled = tokio::time::timeout(
        Duration::from_millis(200),
        call_stdio_mcp_tool(&server, "slow", &json!({}), None),
    )
    .await;
    assert!(cancelled.is_err());
    assert!(wait_for_note(&notes, "cancelled ").await.is_some());
    assert_eq!(pid_of(&server).await?, first_pid);
    Ok(())
}

#[tokio::test]
async fn close_all_stdio_sessions_closes_busy_session_cleanly() -> TestResult {
    let _close_all_lock = super::lock_close_all_test().await;
    let dir = tempfile::tempdir()?;
    let notes = dir.path().join("busy_eof.txt");
    let server = mock_server("busy-close", Some(&notes))?;
    super::protect_test_stdio_session(&server.id);
    pid_of(&server).await?;
    let srv_bg = server.clone();
    let inflight = crate::task_spawn::spawn_erased_value(async move {
        call_stdio_mcp_tool(&srv_bg, "slow", &json!({}), None).await
    });
    assert!(
        wait_for_note(&notes, "slow_started").await.is_some(),
        "slow call must reach the mock server before closing sessions"
    );
    super::unprotect_test_stdio_session(&server.id);
    assert!(crate::mcp_stdio::close_all_stdio_sessions().await);
    let res = tokio::time::timeout(Duration::from_secs(5), inflight).await??;
    assert_eq!(
        res.err().and_then(|e| e.detail_code).as_deref(),
        Some("mcp_stdio_closed")
    );
    assert!(wait_for_note(&notes, "eof").await.is_some());
    Ok(())
}

#[tokio::test]
async fn vault_env_overlay_passes_secrets_blocks_ld_preload_hashes() -> TestResult {
    let dir = tempfile::tempdir()?;
    let vault = bistre_crypto::LocalSecretVault::open(
        dir.path(),
        Some(bistre_crypto::VaultKey::generate()?),
    )?;
    let mut server = mock_server("vault-env-stdio", None)?;
    let _session = SessionGuard::new(server.id.clone());
    server
        .env
        .insert("LD_PRELOAD".to_owned(), "/tmp/evil.so".to_owned());
    crate::mcp::mcp_vault::set_server_env_secret(
        &vault,
        &server.id,
        "TEST_MCP_SECRET",
        "vault-token-77",
    )?;
    server.env_secret_keys = vec!["TEST_MCP_SECRET".to_owned()];
    let resolved = crate::mcp::mcp_vault::resolve_stdio_env(&server, Some(&vault));
    let fp = crate::mcp_era::stdio_session_fingerprint(&server, &resolved);
    assert!(!fp.contains("vault-token-77"));
    let cancel = crate::mcp::mcp_cancel::CancellationToken::new();
    let out = crate::mcp_stdio::call_stdio_mcp_tool_with_env(
        &server,
        &resolved,
        "env_echo",
        &json!({}),
        None,
        &cancel,
    )
    .await?;
    assert_eq!(out.text, "secret=vault-token-77 preload=");
    Ok(())
}

#[tokio::test]
async fn ping_timeout_recycles_stalled_stdio_session() -> TestResult {
    let mut server = mock_server("ping-stall", None)?;
    server.args.push("hang_ping".to_owned());
    let _session = SessionGuard::new(server.id.clone());
    let before = pid_of(&server).await?;
    let env = std::collections::BTreeMap::new();
    let err = crate::mcp_stdio::ping_stdio_session(&server, &env, Duration::from_millis(150))
        .await
        .err()
        .ok_or("stalled ping must time out")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_stdio_timeout"));
    let after = pid_of(&server).await?;
    assert_ne!(before, after);
    Ok(())
}

#[tokio::test]
async fn close_all_stdio_sessions_within_timeout_aborts_kills() -> TestResult {
    let _close_all_lock = super::lock_close_all_test().await;
    let dir = tempfile::tempdir()?;
    let notes = dir.path().join("ignore_eof.txt");
    let mut server = mock_server("hang-eof", Some(&notes))?;
    server.args.push("ignore_eof".to_owned());
    super::protect_test_stdio_session(&server.id);
    let _pid = pid_of(&server).await?;
    super::unprotect_test_stdio_session(&server.id);

    let clean = crate::mcp_stdio::close_all_stdio_sessions_within(Duration::from_millis(150)).await;
    assert!(!clean);
    match bistre_protocol::read_bounded_to_string(&notes, 16 * 1024 * 1024) {
        Ok(content) => assert!(!content.contains("eof\n")),
        Err(err) if err.kind() == std::io::ErrorKind::NotFound => {}
        Err(err) => return Err(err.into()),
    }
    Ok(())
}

#[tokio::test]
async fn reused_stdio_tools_call_never_retries_after_process_death() -> TestResult {
    let dir = tempfile::tempdir()?;
    let notes = dir.path().join("die_once.txt");
    let server = mock_server("die-once-no-retry", Some(&notes))?;
    let _session = SessionGuard::new(server.id.clone());
    let before = pid_of(&server).await?;

    let res = call_stdio_mcp_tool(&server, "die_once", &json!({}), None).await;
    let err = res
        .err()
        .ok_or("side-effecting tools/call must fail instead of retrying")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_stdio_eof"));

    let log = bistre_protocol::read_bounded_to_string(&notes, 16 * 1024 * 1024)?;
    let calls = log.lines().filter(|line| *line == "die_once").count();
    assert_eq!(calls, 1, "tools/call must be sent exactly once");

    let after = pid_of(&server).await?;
    assert_ne!(after, before, "dead session must be dropped for next call");
    Ok(())
}

#[test]
fn stdio_restart_budget_caps_at_three_starts_per_ten_minutes() {
    let id = "budget-test-srv";
    reset_stdio_restart_budget(id);
    let t0 = std::time::Instant::now();
    assert!(super::record_stdio_start(id, t0).is_ok());
    assert!(super::record_stdio_start(id, t0 + Duration::from_secs(10)).is_ok());
    assert!(super::record_stdio_start(id, t0 + Duration::from_secs(20)).is_ok());
    let fourth = super::record_stdio_start(id, t0 + Duration::from_secs(30));
    let code = fourth.err().and_then(|e| e.detail_code);
    assert_eq!(code.as_deref(), Some("mcp_restart_budget_exhausted"));
    assert!(super::record_stdio_start(id, t0 + Duration::from_secs(605)).is_ok());
    reset_stdio_restart_budget(id);
}

#[test]
fn rich_content_persists_image_attachment() -> TestResult {
    use base64::Engine as _;
    let dir = tempfile::tempdir()?;
    let png_b64 =
        base64::engine::general_purpose::STANDARD.encode([137_u8, 80, 78, 71, 13, 10, 26, 10]);
    let payload = serde_json::value::RawValue::from_string(
        json!({
            "isError": false,
            "content": [
                { "type": "text", "text": "Captured viewport" },
                { "type": "image", "mimeType": "image/png", "data": png_b64 }
            ]
        })
        .to_string(),
    )?;
    let parsed = crate::mcp::sanitize::parse_mcp_call_result_raw(&payload, Some(dir.path()))?;
    assert!(!parsed.is_error);
    assert!(parsed.text.contains("Captured viewport"));
    assert_eq!(parsed.media_attachments.len(), 1);
    let first_mime = parsed
        .media_attachments
        .first()
        .map(|a| a.mime_type.as_str());
    assert_eq!(first_mime, Some("image/png"));
    Ok(())
}

#[tokio::test]
async fn closed_stdio_slot_rejects_spawn_before_launching_child() -> TestResult {
    let dir = tempfile::tempdir()?;
    let notes = dir.path().join("should_not_spawn.txt");
    let server = mock_server("closed-slot-race", Some(&notes))?;
    let slot = super::session_slot(&server.id)?;
    let init_guard = slot.init_lock.lock().await;
    slot.closed.store(true, std::sync::atomic::Ordering::SeqCst);
    let cancel = super::CancellationToken::new();
    let env = std::collections::BTreeMap::new();
    let server_clone = server.clone();
    let fut = crate::task_spawn::spawn_erased_value(async move {
        super::get_or_spawn_session(&server_clone, &env, &cancel).await
    });
    tokio::task::yield_now().await;
    drop(init_guard);
    let res = fut.await?;
    close_stdio_session(&server.id);
    let err = res
        .err()
        .ok_or("closed slot must fail without spawning child")?;
    assert_eq!(err.detail_code.as_deref(), Some("mcp_stdio_closed"));
    assert!(
        matches!(
            std::fs::metadata(&notes),
            Err(err) if err.kind() == std::io::ErrorKind::NotFound
        ),
        "closed slot must never spawn the child binary"
    );
    Ok(())
}
