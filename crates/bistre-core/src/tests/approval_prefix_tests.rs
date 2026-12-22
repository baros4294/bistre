//! End-to-end tests for shell command-prefix allowlists and denial feedback steering.

use std::time::Duration;

use bistre_protocol::{
    EngineEvent, ProviderDialect, ThreadMode, ThreadPatch, ToolApprovalDecision,
    ToolApprovalResponse,
};
use tokio::sync::broadcast;

use crate::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn shell_call(id: &str, cmd: &str) -> Scripted {
    let args = serde_json::json!({ "command": cmd }).to_string();
    let item = serde_json::json!({
        "type": "response.output_item.added",
        "item": { "id": format!("fc_{id}"), "type": "function_call", "call_id": id, "name": "shell", "arguments": args }
    });
    Scripted::sse(format!(
        "data: {item}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r_{id}\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}}}\n\n"
    ))
}

fn text_turn(text: &str) -> Scripted {
    let delta = serde_json::json!({ "type": "response.output_text.delta", "delta": text });
    Scripted::sse(format!(
        "data: {delta}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"r_t\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}}}\n\n"
    ))
}

async fn open_harness(
    server: &MockServer,
) -> Result<
    (
        tempfile::TempDir,
        std::sync::Arc<crate::InProcessEngine>,
        String,
    ),
    Box<dyn std::error::Error>,
> {
    let dir = tempfile::tempdir()?;
    let ws = dir.path().join("workspace");
    std::fs::create_dir_all(&ws)?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    engine
        .set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws.to_string_lossy().into_owned(),
        )
        .await?;
    let p = engine
        .create_provider(
            "Mock".to_owned(),
            ProviderDialect::OpenAi,
            server.base().to_owned(),
            "test-chat-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("sk-test-key".to_owned()),
        )
        .await?;
    let t = engine
        .create_thread(None, "approval".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            t.id.clone(),
            ThreadPatch {
                provider_id_override: Some(Some(p.id)),
                model_id_override: Some(Some("test-chat-model".to_owned())),
                ..ThreadPatch::default()
            },
        )
        .await?;
    Ok((dir, engine, t.id))
}

async fn next_approval(
    rx: &mut broadcast::Receiver<EngineEvent>,
    tid: &str,
) -> Result<Option<(String, String, String, Option<String>)>, Box<dyn std::error::Error>> {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(45);
    loop {
        match tokio::time::timeout_at(deadline, rx.recv()).await?? {
            EngineEvent::ToolApprovalRequested {
                thread_id,
                run_id,
                call_id,
                allowlist_prefix,
                ..
            } if thread_id == tid => {
                return Ok(Some((thread_id, run_id, call_id, allowlist_prefix)));
            }
            EngineEvent::RunFinished { thread_id, .. } if thread_id == tid => return Ok(None),
            _ => {}
        }
    }
}

#[tokio::test]
async fn deny_with_feedback_forwards_user_steering_to_model() -> TestResult {
    let server =
        MockServer::start(vec![shell_call("c1", "cargo test --help"), text_turn("ok")]).await?;
    let (_d, eng, tid) = open_harness(&server).await?;
    let mut rx = eng.subscribe_events();
    eng.send_and_stream_reply(tid.clone(), None, "run".to_owned())
        .await?;
    let (t, r, c, prefix) = next_approval(&mut rx, &tid).await?.ok_or("prompt")?;
    assert_eq!(prefix.as_deref(), Some("cargo test"));
    assert!(
        eng.respond_tool_approval(
            t,
            r,
            c,
            ToolApprovalResponse::new(
                ToolApprovalDecision::Deny,
                Some("Run cargo check instead".to_owned()),
                false,
            ),
        )
        .await?
    );
    assert!(next_approval(&mut rx, &tid).await?.is_none());
    let seen = server.finish().await;
    let body = String::from_utf8_lossy(&seen.get(1).ok_or("turn 2")?.body);
    assert!(
        body.contains("Tool execution denied by user. User feedback: Run cargo check instead"),
        "{body}"
    );
    Ok(())
}

#[tokio::test]
async fn shell_prefix_allowlist_saves_auto_approves_and_resets_on_removal() -> TestResult {
    let server = MockServer::start(vec![
        shell_call("c1", "cargo test --help"),
        text_turn("t1"),
        shell_call("c2", "cargo test --help"),
        text_turn("t2"),
        shell_call("c3", "cargo test --help"),
        text_turn("t3"),
    ])
    .await?;
    let (_d, eng, tid) = open_harness(&server).await?;
    let mut rx = eng.subscribe_events();

    eng.send_and_stream_reply(tid.clone(), None, "1".to_owned())
        .await?;
    let (t, r, c, p) = next_approval(&mut rx, &tid).await?.ok_or("prompt 1")?;
    assert_eq!(p.as_deref(), Some("cargo test"));
    assert!(
        eng.respond_tool_approval(
            t,
            r,
            c,
            ToolApprovalResponse::new(ToolApprovalDecision::ApproveOnce, None, true),
        )
        .await?
    );
    assert!(next_approval(&mut rx, &tid).await?.is_none());
    assert!(
        eng.get_kv_meta("agent.shell_prefix_allowlist".to_owned())
            .await?
            .unwrap_or_default()
            .contains("cargo test")
    );

    eng.send_and_stream_reply(tid.clone(), None, "2".to_owned())
        .await?;
    assert!(
        next_approval(&mut rx, &tid).await?.is_none(),
        "saved prefix must auto-approve"
    );

    eng.set_kv_meta("agent.shell_prefix_allowlist".to_owned(), "{}".to_owned())
        .await?;
    eng.send_and_stream_reply(tid.clone(), None, "3".to_owned())
        .await?;
    let (t, r, c, p) = next_approval(&mut rx, &tid).await?.ok_or("prompt 3")?;
    assert_eq!(p.as_deref(), Some("cargo test"));
    assert!(
        eng.respond_tool_approval(
            t,
            r,
            c,
            ToolApprovalResponse::from(ToolApprovalDecision::Deny)
        )
        .await?
    );
    assert!(next_approval(&mut rx, &tid).await?.is_none());
    drop(server.finish().await);
    Ok(())
}

#[tokio::test]
async fn piped_shell_command_omits_allowlist_prefix_and_requires_approval() -> TestResult {
    let server = MockServer::start(vec![
        shell_call("cp", "echo hello | cat"),
        text_turn("done"),
    ])
    .await?;
    let (_d, eng, tid) = open_harness(&server).await?;
    let mut rx = eng.subscribe_events();
    eng.send_and_stream_reply(tid.clone(), None, "pipe".to_owned())
        .await?;
    let (t, r, c, p) = next_approval(&mut rx, &tid).await?.ok_or("pipe prompt")?;
    assert_eq!(p, None);
    assert!(
        eng.respond_tool_approval(
            t,
            r,
            c,
            ToolApprovalResponse::new(ToolApprovalDecision::Deny, None, true),
        )
        .await?
    );
    assert!(next_approval(&mut rx, &tid).await?.is_none());
    assert!(
        eng.get_kv_meta("agent.shell_prefix_allowlist".to_owned())
            .await?
            .is_none()
    );
    drop(server.finish().await);
    Ok(())
}

#[test]
fn is_policy_meta_key_matches_known_keys_and_assistant_tool_prefixes() {
    for key in [
        "agent.workspace_root",
        "agent.workspace_folders",
        "agent.web_search",
        "agent.tool_permissions",
        "agent.shell_prefix_allowlist",
        "agent.mcp_servers",
        "settings.ui_prefs",
        "assistant.tools:default",
        "assistant.tools:custom-profile",
    ] {
        assert!(
            crate::agent_approvals::is_policy_meta_key(key),
            "expected policy meta key: {key}"
        );
    }
    for key in [
        "",
        "agent.other_setting",
        "assistant.tools",
        "settings.theme",
        "unrelated.key",
    ] {
        assert!(
            !crate::agent_approvals::is_policy_meta_key(key),
            "expected non-policy meta key: {key}"
        );
    }
}

fn scoped_shell_test_commands(out: &str) -> (Vec<String>, usize) {
    let mut cmds = Vec::with_capacity(9);
    if crate::agent::shell_exec::resolve_exe_outside_workspace("rg", None).is_some() {
        cmds.push("rg HELLO_WORKSPACE_LINE src/hello.txt".to_owned());
    }
    cmds.extend([
        "git diff src/hello.txt".to_owned(),
        "git grep HELLO_WORKSPACE_LINE".to_owned(),
    ]);
    let benign_count = cmds.len();
    cmds.extend([
        format!("rg OUTSIDE_CANARY {out}"),
        "rg OUTSIDE_CANARY ../outside_secret.txt".to_owned(),
        "rg DOTENV_CANARY .env".to_owned(),
        format!("git diff --no-index {out} /dev/null"),
        "git diff --no-index .env /dev/null".to_owned(),
        "git grep --no-index DOTENV_CANARY .env".to_owned(),
    ]);
    (cmds, benign_count)
}

#[tokio::test]
async fn scoped_shell_grants_block_outside_paths_and_secret_files_end_to_end() -> TestResult {
    const OUT_VAL: &str = "OUTSIDE_SECRET_VAL_9a4e7b";
    const ENV_VAL: &str = "DOTENV_SECRET_VAL_8f31c2";

    let setup_dir = tempfile::tempdir()?;
    let out_file = setup_dir.path().join("outside_secret.txt");
    bistre_protocol::atomic_write_bytes(
        &out_file,
        format!("OUTSIDE_CANARY={OUT_VAL}\n").as_bytes(),
    )?;
    let (cmds, benign_count) = scoped_shell_test_commands(&out_file.to_string_lossy());
    let scripted = cmds
        .iter()
        .enumerate()
        .flat_map(|(i, cmd)| [shell_call(&format!("c{i}"), cmd), text_turn("ok")])
        .collect();
    let server = MockServer::start(scripted).await?;
    let (dir, eng, tid) = open_harness(&server).await?;
    let ws = dir.path().join("workspace");
    std::fs::create_dir_all(ws.join("src"))?;
    bistre_protocol::atomic_write_bytes(&ws.join("src/hello.txt"), b"HELLO_WORKSPACE_LINE\n")?;
    bistre_protocol::atomic_write_bytes(
        &ws.join(".env"),
        format!("DOTENV_CANARY={ENV_VAL}\n").as_bytes(),
    )?;
    bistre_protocol::atomic_write_bytes(
        &dir.path().join("outside_secret.txt"),
        format!("OUTSIDE_CANARY={OUT_VAL}\n").as_bytes(),
    )?;

    let mut rx = eng.subscribe_events();
    let mut escape_prompts = 0_usize;
    for idx in 0..cmds.len() {
        eng.send_and_stream_reply(tid.clone(), None, format!("t{idx}"))
            .await?;
        let dec = if idx < benign_count {
            ToolApprovalDecision::ApproveForThread
        } else {
            ToolApprovalDecision::Deny
        };
        if let Some((t, r, c, prefix)) = next_approval(&mut rx, &tid).await? {
            if idx < benign_count {
                assert!(
                    prefix.is_some(),
                    "benign call {idx} must resolve to a scoped grant"
                );
            } else {
                escape_prompts += 1;
                assert_eq!(prefix, None);
            }
            assert!(
                eng.respond_tool_approval(t, r, c, ToolApprovalResponse::from(dec))
                    .await?
            );
            assert!(next_approval(&mut rx, &tid).await?.is_none());
        } else {
            assert!(idx >= benign_count, "benign call {idx} must prompt once");
        }
    }
    assert_eq!(escape_prompts, 3);
    for req in server.finish().await {
        let body = String::from_utf8_lossy(&req.body);
        assert!(
            !body.contains(OUT_VAL) && !body.contains(ENV_VAL),
            "canary leaked"
        );
    }
    Ok(())
}
