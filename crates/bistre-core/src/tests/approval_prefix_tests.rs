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
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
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
