use std::time::Duration;

use bistre_protocol::{EngineEvent, NodeRole, ProviderDialect, RunStatus, ThreadMode, TrustPreset};
use serde_json::{Value, json};
use tokio::sync::broadcast;

use super::*;
use crate::tests::test_support::{MockServer, Scripted};

type TestResult = Result<(), Box<dyn std::error::Error>>;

fn tool_turn(call_id: &str, name: &str, args: &Value) -> Scripted {
    let item = json!({
        "type": "response.output_item.added",
        "item": {
            "id": format!("fc_{call_id}"),
            "type": "function_call",
            "call_id": call_id,
            "name": name,
            "arguments": args.to_string(),
        }
    });
    Scripted::sse(format!(
        "data: {item}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"resp_{call_id}\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}}}\n\n"
    ))
}

fn text_turn(text: &str) -> Scripted {
    let delta = json!({ "type": "response.output_text.delta", "delta": text });
    Scripted::sse(format!(
        "data: {delta}\n\ndata: {{\"type\":\"response.completed\",\"response\":{{\"id\":\"resp_text\",\"usage\":{{\"input_tokens\":10,\"output_tokens\":5}}}}}}\n\n"
    ))
}

#[test]
fn tasks_are_bounded_and_schema_exposes_optional_handoff_fields() -> BistreResult<()> {
    assert!(parse_tasks(&json!({ "tasks": [] })).is_err());
    assert!(parse_tasks(&json!({ "tasks": ["a", "b", "c", "d"] })).is_err());
    assert!(parse_tasks(&json!({ "tasks": ["  "] })).is_err());
    let tasks = parse_tasks(&json!({ "tasks": [" find the parser ", "list docs"] }))?;
    assert_eq!(tasks, ["find the parser", "list docs"]);

    let def = schema();
    let props = def.pointer("/parameters/properties");
    assert!(props.and_then(|p| p.get("solved_locked")).is_some());
    assert!(props.and_then(|p| p.get("dismissed")).is_some());
    assert_eq!(def.pointer("/parameters/required"), Some(&json!(["tasks"])));
    Ok(())
}

async fn wait_for_parent_run(
    rx: &mut broadcast::Receiver<EngineEvent>,
    thread_id: &str,
) -> TestResult {
    let deadline = tokio::time::Instant::now() + Duration::from_secs(15);
    loop {
        match tokio::time::timeout_at(deadline, rx.recv()).await {
            Ok(Ok(EngineEvent::RunStateChanged { run }))
                if run.thread_id == thread_id && run.parent_run_id.is_none() =>
            {
                if matches!(
                    run.status,
                    RunStatus::Completed | RunStatus::Failed | RunStatus::Cancelled
                ) {
                    assert_eq!(run.status, RunStatus::Completed);
                    return Ok(());
                }
            }
            Ok(Ok(_) | Err(broadcast::error::RecvError::Lagged(_))) => {}
            Ok(Err(broadcast::error::RecvError::Closed)) => return Err("event bus closed".into()),
            Err(_) => return Err("timed out waiting for run".into()),
        }
    }
}

async fn seed_handoff_thread(
    engine: &crate::InProcessEngine,
    base_url: &str,
) -> Result<(String, String), Box<dyn std::error::Error>> {
    let provider = engine
        .create_provider(
            "Mock".to_owned(),
            ProviderDialect::OpenAi,
            base_url.to_owned(),
            "test-chat-model".to_owned(),
            "openai".to_owned(),
            String::new(),
            Some("k".to_owned()),
        )
        .await?;
    let thread = engine
        .create_thread(None, "handoff".to_owned(), ThreadMode::Act, None, None)
        .await?;
    engine
        .update_thread(
            thread.id.clone(),
            bistre_protocol::ThreadPatch {
                provider_id_override: Some(Some(provider.id)),
                model_id_override: Some(Some("test-chat-model".to_owned())),
                ..bistre_protocol::ThreadPatch::default()
            },
        )
        .await?;
    let s1 = engine
        .append_node(
            thread.id.clone(),
            None,
            NodeRole::CompactionSummary,
            "Prior recap.\n\n## Solved & Locked\n- Schema v14 is locked\n\n## Dismissed / Working-as-Intended\n- Polling loop (Notify is WAI)".to_owned(),
            Some(json!({ "compaction": true }).to_string()),
        )
        .await?;
    Ok((thread.id, s1.id))
}

#[tokio::test]
async fn delegated_helper_inherits_compacted_ledgers_and_folds_new_ones_forward() -> TestResult {
    let dir = tempfile::tempdir()?;
    let engine =
        crate::InProcessEngine::open_for_test(dir.path(), crate::http_clients::provider_client()?)?;
    let ws_dir = dir.path().join("ws");
    std::fs::create_dir_all(&ws_dir)?;
    bistre_protocol::atomic_write_bytes(&ws_dir.join("note.txt"), b"hello world\n")?;
    engine
        .set_kv_meta(
            "agent.workspace_root".to_owned(),
            ws_dir.display().to_string(),
        )
        .await?;
    let mut settings = engine.load_settings().await?;
    settings.trust_preset = TrustPreset::GuidedCraft;
    engine.save_settings(settings).await?;
    engine
        .set_kv_meta(
            "agent.tool_permissions".to_owned(),
            r#"{"agent_delegate":"allow"}"#.to_owned(),
        )
        .await?;

    let server = MockServer::start(vec![
        tool_turn(
            "call_1",
            "agent_delegate",
            &json!({
                "tasks": ["inspect note.txt"],
                "solved_locked": ["Keep public API unchanged"]
            }),
        ),
        text_turn(
            "note.txt verified.\n\n## Solved & Locked\n- note.txt contains hello world\n\n## Dismissed / Working-as-Intended\n- Rewriting note.txt (read-only check)",
        ),
        text_turn("all done"),
    ])
    .await?;

    let (thread_id, s1_id) = seed_handoff_thread(&engine, server.base()).await?;
    let mut rx = engine.subscribe_events();
    engine
        .send_and_stream_reply(thread_id.clone(), Some(s1_id), "delegate check".to_owned())
        .await?;
    wait_for_parent_run(&mut rx, &thread_id).await?;

    let requests = server.finish().await;
    assert_eq!(requests.len(), 3);
    let helper_req = requests
        .get(1)
        .ok_or("missing helper request")?
        .body_json()?
        .to_string();
    assert!(helper_req.contains("[Active Stage Handoff]"));
    assert!(helper_req.contains("Schema v14 is locked"));
    assert!(helper_req.contains("Keep public API unchanged"));
    assert!(helper_req.contains("Polling loop (Notify is WAI)"));

    let compacted = engine
        .compact_thread(
            thread_id,
            2,
            Some("Post-delegation recap.".to_owned()),
            None,
        )
        .await?;
    assert!(compacted.content.contains("Schema v14 is locked"));
    assert!(compacted.content.contains("note.txt contains hello world"));
    assert!(compacted.content.contains("Polling loop (Notify is WAI)"));
    assert!(
        compacted
            .content
            .contains("Rewriting note.txt (read-only check)")
    );
    Ok(())
}
