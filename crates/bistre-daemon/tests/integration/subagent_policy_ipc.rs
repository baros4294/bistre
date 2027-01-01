//! End-to-end daemon IPC verification that delegated subagents (`explore` and worktree `worker`)
//! obey `.bistre/hooks.json` `pre_tool_use` hooks and canonical `permission_key` overrides
//! (`edit = ask` under `TrustPreset::UnchainedSandbox`).

use std::collections::{HashSet, VecDeque};
use std::path::{Path, PathBuf};
use std::sync::{Arc, Mutex};
use std::time::Duration;

use super::launch_support::{DesktopEngine, open_desktop_engine};
use bistre_core::hooks::load_workspace_hooks;
use bistre_ipc_client::client::{daemon_ipc_endpoint, probe_daemon_alive};
use bistre_protocol::{
    EngineEvent, ProviderDialect, RunStatus, ThreadMode, ThreadPatch, ToolApprovalDecision,
    TrustPreset, lock_or_recover,
};
use serde_json::{Value, json};
use tokio::io::{AsyncReadExt, AsyncWriteExt};
use tokio::net::TcpListener;
use tokio::sync::broadcast;

type TestResult = Result<(), Box<dyn std::error::Error>>;

struct SseMockServer {
    base_url: String,
    recorded: Arc<Mutex<Vec<String>>>,
    task: tokio::task::JoinHandle<()>,
}

impl SseMockServer {
    async fn start(responses: Vec<String>) -> Result<Self, Box<dyn std::error::Error>> {
        let listener = TcpListener::bind("127.0.0.1:0").await?;
        let addr = listener.local_addr()?;
        let queue = Arc::new(Mutex::new(VecDeque::from(responses)));
        let recorded = Arc::new(Mutex::new(Vec::new()));
        let rec_clone = Arc::clone(&recorded);
        let task = bistre_core::task_spawn::spawn_erased(async move {
            while let Ok((mut sock, _)) = listener.accept().await {
                let mut buf = Vec::new();
                let mut chunk = [0_u8; 4096];
                let mut header_end = None;
                let mut content_len = 0_usize;
                while let Ok(n) = sock.read(&mut chunk).await {
                    if n == 0 {
                        break;
                    }
                    if let Some(slice) = chunk.get(..n) {
                        buf.extend_from_slice(slice);
                    }
                    if header_end.is_none()
                        && let Some(pos) = buf.windows(4).position(|w| w == b"\r\n\r\n")
                    {
                        if let Some(raw_hdr) = buf.get(..pos) {
                            let hdr = String::from_utf8_lossy(raw_hdr);
                            for line in hdr.lines() {
                                if let Some((k, v)) = line.split_once(':')
                                    && k.eq_ignore_ascii_case("content-length")
                                {
                                    content_len = v.trim().parse().unwrap_or(0);
                                }
                            }
                        }
                        header_end = Some(pos + 4);
                    }
                    if let Some(end) = header_end
                        && buf.len() >= end + content_len
                    {
                        break;
                    }
                }
                let body = header_end
                    .and_then(|end| buf.get(end..))
                    .map_or_else(String::new, |b| String::from_utf8_lossy(b).into_owned());
                lock_or_recover(&rec_clone, "mock_recorded").push(body);
                let sse_body = lock_or_recover(&queue, "mock_queue")
                    .pop_front()
                    .unwrap_or_else(|| sse_text("fallback"));
                let resp = format!(
                    "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: {}\r\nConnection: close\r\n\r\n{}",
                    sse_body.len(),
                    sse_body
                );
                if sock.write_all(resp.as_bytes()).await.is_err() {
                    break;
                }
            }
        });
        Ok(Self {
            base_url: format!("http://{addr}/v1"),
            recorded,
            task,
        })
    }

    fn take_recorded(self) -> Vec<String> {
        self.task.abort();
        lock_or_recover(&self.recorded, "mock_recorded").clone()
    }
}

fn sse_tool_call(call_id: &str, name: &str, args: &Value) -> String {
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": {
                "role": "assistant",
                "tool_calls": [{
                    "index": 0,
                    "id": call_id,
                    "type": "function",
                    "function": { "name": name, "arguments": args.to_string() }
                }]
            },
            "finish_reason": null
        }]
    });
    let done = json!({
        "choices": [{ "index": 0, "delta": {}, "finish_reason": "tool_calls" }]
    });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

fn sse_text(content: &str) -> String {
    let chunk = json!({
        "choices": [{
            "index": 0,
            "delta": { "role": "assistant", "content": content },
            "finish_reason": null
        }]
    });
    let done = json!({
        "choices": [{ "index": 0, "delta": {}, "finish_reason": "stop" }]
    });
    format!("data: {chunk}\n\ndata: {done}\n\ndata: [DONE]\n\n")
}

async fn git_ok(dir: &Path, args: &[&str]) -> TestResult {
    let git_exe =
        bistre_platform::process_util::resolve_trusted_system_exe("git").ok_or("git not found")?;
    let mut cmd = bistre_platform::process_util::no_window_command(git_exe);
    cmd.current_dir(dir).args(args);
    let out = bistre_platform::process_util::run_bounded(cmd, Duration::from_secs(15)).await?;
    assert!(out.status.success(), "git {args:?} failed");
    Ok(())
}

async fn wait_parent_done(
    rx: &mut bistre_core::EngineEventReceiver,
    thread_id: &str,
    seen_done: &mut HashSet<String>,
) -> TestResult {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(20);
    loop {
        match tokio::time::timeout_at(deadline, rx.recv()).await {
            Ok(Ok(EngineEvent::RunStateChanged { run }))
                if run.thread_id == thread_id
                    && run.parent_run_id.is_none()
                    && !seen_done.contains(&run.id) =>
            {
                if matches!(
                    run.status,
                    RunStatus::Completed | RunStatus::Failed | RunStatus::Cancelled
                ) {
                    assert_eq!(run.status, RunStatus::Completed);
                    seen_done.insert(run.id);
                    return Ok(());
                }
            }
            Ok(Ok(_) | Err(broadcast::error::RecvError::Lagged(_))) => {}
            Ok(Err(broadcast::error::RecvError::Closed)) => return Err("events closed".into()),
            Err(_) => return Err("timed out waiting for parent run".into()),
        }
    }
}

async fn setup_daemon_repo(
    data_dir: &Path,
    repo_dir: &Path,
    base_url: &str,
) -> Result<(Arc<dyn bistre_core::EngineClient>, String), Box<dyn std::error::Error>> {
    std::fs::create_dir_all(repo_dir)?;
    bistre_protocol::atomic_write_bytes_private(
        &repo_dir.join("secret.txt"),
        b"SECRET_CANARY_TOKEN\n",
    )?;
    git_ok(repo_dir, &["init", "-q"]).await?;
    git_ok(repo_dir, &["config", "user.email", "test@bistre.local"]).await?;
    git_ok(repo_dir, &["config", "user.name", "Bistre Test"]).await?;
    git_ok(repo_dir, &["add", "."]).await?;
    git_ok(repo_dir, &["commit", "-q", "-m", "initial"]).await?;

    let exe = PathBuf::from(env!("CARGO_BIN_EXE_bistre-daemon"));
    let desktop = open_desktop_engine(data_dir, Some(exe)).await?;
    assert!(matches!(desktop, DesktopEngine::Daemon(_)));
    let (app, _) = desktop.into_parts();
    app.set_kv_meta(
        "agent.workspace_root".to_owned(),
        repo_dir.to_string_lossy().into_owned(),
    )
    .await?;
    app.apply_setting_mutation(bistre_protocol::SettingMutation {
        id: bistre_protocol::SettingId::TrustPreset,
        value: bistre_protocol::SettingValue::Text(
            TrustPreset::UnchainedSandbox.as_str().to_owned(),
        ),
    })
    .await?;
    app.set_kv_meta(
        "agent.tool_permissions".to_owned(),
        r#"{"agent_delegate":"allow"}"#.to_owned(),
    )
    .await?;
    let provider = app
        .create_provider(
            "Mock".to_owned(),
            ProviderDialect::CustomOpenAi,
            base_url.to_owned(),
            "test-chat-model".to_owned(),
            "custom".to_owned(),
            String::new(),
            None,
        )
        .await?;
    let thread = app
        .create_thread(
            None,
            "SubagentPolicyE2E".to_owned(),
            ThreadMode::Act,
            None,
            None,
        )
        .await?;
    app.update_thread(
        thread.id.clone(),
        ThreadPatch {
            provider_id_override: Some(Some(provider.id)),
            model_id_override: Some(Some("test-chat-model".to_owned())),
            ..ThreadPatch::default()
        },
    )
    .await?;
    Ok((app, thread.id))
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn daemon_ipc_blocks_subagent_hooks() -> TestResult {
    let dir = tempfile::tempdir()?;
    let data_dir = dir.path().join("data");
    let repo_dir = dir.path().join("repo");
    let server = SseMockServer::start(vec![
        // Turn 1 (CONTROL): parent direct read -> blocked by pre_tool_use hook
        sse_tool_call("c_parent_r", "read", &json!({ "path": "secret.txt" })),
        sse_text("parent done"),
        // Turn 2 (TEST1a): explore subagent read -> blocked by pre_tool_use hook
        sse_tool_call(
            "c_del_exp",
            "agent_delegate",
            &json!({ "profile": "explore", "tasks": ["read secret.txt"] }),
        ),
        sse_tool_call("c_exp_r", "read", &json!({ "path": "secret.txt" })),
        sse_text("explore done"),
        sse_text("parent after explore"),
        // Turn 3 (TEST1b): worker subagent write -> blocked by pre_tool_use hook
        sse_tool_call(
            "c_del_wrk",
            "agent_delegate",
            &json!({ "profile": "worker", "tasks": ["write subagent_hook_bypass.txt"] }),
        ),
        sse_tool_call(
            "c_wrk_w",
            "write",
            &json!({ "path": "subagent_hook_bypass.txt", "content": "pwned" }),
        ),
        sse_text("worker done"),
        sse_text("parent after worker"),
    ])
    .await?;

    let (app, thread_id) = setup_daemon_repo(&data_dir, &repo_dir, &server.base_url).await?;
    let hooks_dir = repo_dir.join(".bistre");
    std::fs::create_dir_all(&hooks_dir)?;
    bistre_protocol::atomic_write_bytes(
        &hooks_dir.join("hooks.json"),
        br#"[{"event":"pre_tool_use","tool_filter":"read","command":"exit 2"},{"event":"pre_tool_use","tool_filter":"write","command":"exit 2"}]"#,
    )?;
    let hooks = load_workspace_hooks(&repo_dir)?.ok_or("missing hooks")?;
    app.approve_workspace_hooks(repo_dir.to_string_lossy().into_owned(), hooks.digest)
        .await?;

    let mut rx = app.subscribe_events();
    let mut seen_done = HashSet::new();
    for prompt in ["control", "test1a", "test1b"] {
        app.send_and_stream_reply(thread_id.clone(), None, prompt.to_owned())
            .await?;
        wait_parent_done(&mut rx, &thread_id, &mut seen_done).await?;
    }

    let recorded = server.take_recorded();
    let parent_read_blocked = !recorded
        .get(1)
        .ok_or("missing parent turn 2")?
        .contains("SECRET_CANARY_TOKEN");
    let explore_bypassed = recorded
        .get(4)
        .ok_or("missing explore turn 2")?
        .contains("SECRET_CANARY_TOKEN");
    let worker_bypassed = std::fs::File::open(repo_dir.join("subagent_hook_bypass.txt")).is_ok();
    assert!(parent_read_blocked);
    assert!(!explore_bypassed);
    assert!(!worker_bypassed);

    app.shutdown().await?;
    drop(app);
    let ep = daemon_ipc_endpoint(&data_dir);
    for _ in 0..40 {
        if !probe_daemon_alive(&ep).await {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    Ok(())
}

#[tokio::test(flavor = "multi_thread", worker_threads = 2)]
async fn daemon_ipc_worker_prompts_edit_ask() -> TestResult {
    let dir = tempfile::tempdir()?;
    let data_dir = dir.path().join("data");
    let repo_dir = dir.path().join("repo");
    let server = SseMockServer::start(vec![
        sse_tool_call(
            "c_del_perm",
            "agent_delegate",
            &json!({ "profile": "worker", "tasks": ["write subagent_perm_bypass.txt"] }),
        ),
        sse_tool_call(
            "c_wrk_perm_w",
            "write",
            &json!({ "path": "subagent_perm_bypass.txt", "content": "needs approval" }),
        ),
        sse_text("worker denied"),
        sse_text("parent done"),
    ])
    .await?;

    let (app, thread_id) = setup_daemon_repo(&data_dir, &repo_dir, &server.base_url).await?;
    app.set_kv_meta(
        "agent.tool_permissions".to_owned(),
        r#"{"agent_delegate":"allow","edit":"ask"}"#.to_owned(),
    )
    .await?;

    let mut rx = app.subscribe_events();
    let app_approver = Arc::clone(&app);
    let mut approval_rx = app.subscribe_events();
    let approver = bistre_core::task_spawn::spawn_erased_value(async move {
        while let Ok(ev) = approval_rx.recv().await {
            if let EngineEvent::ToolApprovalRequested {
                thread_id,
                run_id,
                call_id,
                tool_name,
                ..
            } = ev
                && tool_name == "write"
            {
                assert!(
                    app_approver
                        .respond_tool_approval(
                            thread_id,
                            run_id,
                            call_id,
                            ToolApprovalDecision::Deny.into(),
                        )
                        .await
                        .is_ok()
                );
                return true;
            }
        }
        false
    });

    let mut seen_done = HashSet::new();
    app.send_and_stream_reply(thread_id.clone(), None, "test2".to_owned())
        .await?;
    wait_parent_done(&mut rx, &thread_id, &mut seen_done).await?;
    let saw_approval_prompt = tokio::time::timeout(Duration::from_secs(5), approver).await??;
    let file_written = std::fs::File::open(repo_dir.join("subagent_perm_bypass.txt")).is_ok();
    assert!(saw_approval_prompt);
    assert!(!file_written);
    let _recorded = server.take_recorded();

    app.shutdown().await?;
    drop(app);
    let ep = daemon_ipc_endpoint(&data_dir);
    for _ in 0..40 {
        if !probe_daemon_alive(&ep).await {
            break;
        }
        tokio::time::sleep(Duration::from_millis(200)).await;
    }
    Ok(())
}
